//
//  PageStructureUndoTests.swift
//  MultiScanTests
//
//  Undoing changes to a project's pages when the project isn't as it was any more (`PageArchive.swift`): a deleted page finds its place again after scans were separated or pages added, a page never comes back without its picture, an illustration captured since is kept. And what happens to the pages when the store can't be written.
//
//  Separated pages are put together by hand here; `PageSeparationTests` makes them with the real pipeline. (`PageSelectionTests` has the ordinary case: a deletion undone right away.)
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Undoing changes to pages")
struct PageStructureUndoTests {
    let container = Fixtures.container()
    private static let scanBytes = Data(repeating: 7, count: 2048)

    private func texts(of document: Document) -> [String] {
        Fixtures.sortedPages(of: document).map(\.plainText)
    }

    private func makeState(for document: Document, isSyncing: Bool = false) -> (NavigationState, UndoManager) {
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("structure-undo")), isSyncing: isSyncing)
        state.setupNavigation(for: document)
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        state.undoManager = undoManager
        return (state, undoManager)
    }

    private func act(_ undoManager: UndoManager, _ body: () throws -> Void) rethrows {
        undoManager.beginUndoGrouping()
        defer { undoManager.endUndoGrouping() }
        try body()
    }

    /// Has the pages with these numbers share a scan, as its left and right half.
    @discardableResult
    private func separate(_ first: Page, _ second: Page, in document: Document) throws -> SharedScan {
        let context = try #require(document.modelContext)
        let scan = SharedScan(imageData: Self.scanBytes, originalFileName: "spread.jpg", document: document)
        context.insert(scan)
        document.sharedScans?.append(scan)
        for (index, page) in [first, second].enumerated() {
            page.sharedScan = scan
            page.splitPosition = index + 1
            page.imageCrop = CGRect(x: 0.5 * Double(index), y: 0, width: 0.5, height: 1)
        }
        try context.save()
        return scan
    }

    /// Puts a page in after `page`, moving the later ones up: what an import and Smart Separate do, neither of which can be undone.
    @discardableResult
    private func insert(_ text: String, after page: Page, in document: Document) throws -> Page {
        for other in document.unwrappedPages where other.pageNumber > page.pageNumber { other.pageNumber += 1 }
        let inserted = Page(pageNumber: page.pageNumber + 1, text: text, imageData: nil)
        inserted.document = document
        document.pages?.append(inserted)
        document.totalPages += 1
        TextExportCacheService.shiftEntries(from: inserted.pageNumber, by: 1, in: document)
        TextExportCacheService.replaceEntries(for: [inserted], in: document)
        try document.modelContext?.save()
        return inserted
    }

    // MARK: Where a deleted page comes back

    @Test func aDeletedPageComesBackBetweenItsNeighbors() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C", "D", "E"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        pages[2].sectionTitle = "Chapter One"
        let (state, undoManager) = makeState(for: document)
        act(undoManager) { state.deletePages([pages[2], pages[3]], modelContext: container.mainContext) }
        #expect(pages[4].sectionTitle == "Chapter One")

        // Both pages in front are separated, which the undo history knows nothing of.
        try separate(pages[0], insert("A2", after: pages[0], in: document), in: document)
        try separate(pages[1], insert("B2", after: pages[1], in: document), in: document)
        #expect(texts(of: document) == ["A", "A2", "B", "B2", "E"])

        undoManager.undo()
        #expect(texts(of: document) == ["A", "A2", "B", "B2", "C", "D", "E"])
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == Array(1...7))
        #expect(Fixtures.sortedPages(of: document).map(\.sectionTitle) == [nil, nil, nil, nil, "Chapter One", nil, nil])
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["A", "A2", "B", "B2", "C", "D", "E"])
    }

    @Test func theLastPageComesBackAfterThePageItFollowedAndNotBetweenItsHalves() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let (state, undoManager) = makeState(for: document)
        act(undoManager) { state.deletePages([pages[2]], modelContext: container.mainContext) }
        try separate(pages[1], insert("B2", after: pages[1], in: document), in: document)

        undoManager.undo()
        #expect(texts(of: document) == ["A", "B", "B2", "C"])
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == [1, 2, 3, 4])
    }

    @Test func pagesDeletedFromSeveralPlacesComeBackInOneWrite() throws {
        let names = (1...12).map { "page \($0)" }
        let document = Fixtures.makeProject(texts: names, in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let (state, undoManager) = makeState(for: document)
        act(undoManager) { state.deletePages([pages[0], pages[1], pages[4], pages[7], pages[10], pages[11]], modelContext: container.mainContext) }
        undoManager.undo()
        #expect(texts(of: document) == names)
        #expect(document.totalPages == 12)
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == names)
    }

    // MARK: Pictures

    @Test func aHalfComesBackWithItsPictureAfterTheOtherWasRejoined() throws {
        let context = container.mainContext
        let document = Fixtures.makeProject(texts: ["left", "right", "after"], in: context)
        let pages = Fixtures.sortedPages(of: document)
        try separate(pages[0], pages[1], in: document)
        let (state, undoManager) = makeState(for: document)
        act(undoManager) { state.deletePages([pages[1]], modelContext: context) }

        // The scan goes onto the page that is left, and an undo of that never happens (it was used up while pages were being imported).
        _ = try PageSeparationService.rejoin(pages[0], thumbnailData: nil, navigationState: state, context: context)
        #expect(document.unwrappedSharedScans.isEmpty)

        undoManager.undo()
        let restored = Fixtures.sortedPages(of: document)
        #expect(restored.map(\.plainText) == ["left", "right", "after"])
        #expect(restored[1].sourceImageData == Self.scanBytes)
        #expect(restored[1].imageCrop == CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        #expect(restored[0].sourceImageData == Self.scanBytes && restored[0].imageCrop == nil)
    }

    @Test func aRejoinedPageShowsItsTextAlthoughAHalfWasNeverRead() throws {
        let context = container.mainContext
        let document = Fixtures.makeProject(texts: ["", "right", "after"], in: context)
        let pages = Fixtures.sortedPages(of: document)
        pages[0].recognitionState = .pending
        try separate(pages[0], pages[1], in: document)
        let (state, undoManager) = makeState(for: document)
        let rejoined = try PageSeparationService.rejoin(pages[1], thumbnailData: nil, navigationState: state, context: context)
        #expect(rejoined.survivor === pages[0])
        #expect(pages[0].plainText == "right" && pages[0].recognitionState == .recognized)

        // The undo says again which one is waiting.
        act(undoManager) { state.registerStructureChange(rejoined.change, actionName: "Rejoin") }
        undoManager.undo()
        #expect(Fixtures.sortedPages(of: document).map(\.recognitionState) == [.pending, .recognized, .recognized])

        // Nothing read at all: still waiting.
        let waiting = Fixtures.sortedPages(of: document)
        waiting[1].attributedText = NSAttributedString(string: "")
        waiting[1].recognitionState = .empty
        let again = try PageSeparationService.rejoin(waiting[0], thumbnailData: nil, navigationState: state, context: context)
        #expect(again.survivor.recognitionState == .pending)
    }

    // MARK: Illustrations captured since

    @Test func illustrationsCapturedOnAJoinedPageGoToTheHalfTheyAreOn() throws {
        let context = container.mainContext
        let document = Fixtures.makeProject(texts: ["left", "right", "after"], in: context)
        let pages = Fixtures.sortedPages(of: document)
        try separate(pages[0], pages[1], in: document)
        // One that was on the left half before.
        let old = PageCapture(page: pages[0], imageData: Data([1]), thumbnailData: nil, normalizedRect: CGRect(x: 0.2, y: 0.1, width: 0.4, height: 0.2), pixelSize: CGSize(width: 10, height: 10))
        context.insert(old)
        pages[0].captures?.append(old)
        pages[0].attributedText = try #require(PageRecognitionService.reconcilingCaptureReferences(in: pages[0].attributedText, with: [old]))
        try context.save()

        let (state, undoManager) = makeState(for: document)
        let rejoined = try PageSeparationService.rejoin(pages[0], thumbnailData: nil, navigationState: state, context: context)
        act(undoManager) { state.registerStructureChange(rejoined.change, actionName: "Rejoin") }
        let joined = rejoined.survivor
        #expect(abs(old.normalizedRect.minX - 0.1) < 0.0001)

        // On the joined page: a new one on the right-hand side, and the old one captured again a little further down.
        let new = PageCapture(page: joined, imageData: Data([2]), thumbnailData: nil, normalizedRect: CGRect(x: 0.6, y: 0.5, width: 0.2, height: 0.2), pixelSize: CGSize(width: 20, height: 20), isDraft: true)
        context.insert(new)
        joined.captures?.append(new)
        joined.attributedText = try #require(PageRecognitionService.reconcilingCaptureReferences(in: joined.attributedText, with: joined.unwrappedCaptures))
        old.imageData = Data([3])
        old.normalizedRect = CGRect(x: 0.1, y: 0.4, width: 0.3, height: 0.2)
        old.pixelWidth = 33
        old.lastModified = Date(timeIntervalSinceNow: 1)
        let joinedText = joined.plainText

        undoManager.undo()
        let halves = Fixtures.sortedPages(of: document)
        #expect(halves[1].unwrappedCaptures.map(\.uuid) == [new.uuid] && halves[0].unwrappedCaptures.map(\.uuid) == [old.uuid])
        #expect(InlineAttachments.captureIDs(in: halves[1].attributedText) == [new.uuid].compactMap { $0 })
        #expect(InlineAttachments.captureIDs(in: halves[0].attributedText) == [old.uuid].compactMap { $0 })
        #expect(halves[1].plainText.contains("right"))
        // Measured on the half: twice as wide there, and from its own left edge.
        #expect(abs(new.normalizedRect.minX - 0.2) < 0.0001 && abs(new.normalizedRect.width - 0.4) < 0.0001)
        #expect(abs(old.normalizedRect.minX - 0.2) < 0.0001 && abs(old.normalizedRect.minY - 0.4) < 0.0001)
        #expect(new.isDraft && old.imageData == Data([3]) && old.pixelWidth == 33)
        #expect(TextExportCacheService.loadFreshCache(from: document) != nil)

        // Redo: the joined page as it was, with both.
        undoManager.redo()
        #expect(joined.plainText == joinedText)
        #expect(Set(joined.unwrappedCaptures.map(\.uuid)) == [old.uuid, new.uuid])
    }

    // MARK: Text read again in several pages

    @Test func aBatchWritesTheCacheOnceAndSoDoesItsUndo() async throws {
        let document = Fixtures.makeProject(texts: ["one", "two", "three"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let (state, undoManager) = makeState(for: document)
        let cacheBefore = document.textExportCache

        var replaced: [(page: Page, previous: PageReading)] = []
        var entries: [PersistentIdentifier: PageCacheEntry] = [:]
        for page in pages.prefix(2) {
            page.visionTranscript = "transcript \(page.pageNumber)"
            replaced.append((page, try await PageRecognitionService.restoreVisionText(page, isPartOfBatch: true)))
            entries[page.persistentModelID] = PageCacheEntry(from: page)
        }
        #expect(document.textExportCache == cacheBefore)
        // Edited before the run has ended: the edit is what the cache gets.
        pages[1].attributedText = NSAttributedString(string: "edited meanwhile")
        pages[1].lastModified = Date(timeIntervalSinceNow: 1)
        state.finishBatch(entries)
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["transcript 1", "edited meanwhile", "three"])

        act(undoManager) { state.registerTextReplacements(replaced, actionName: "Restore") }
        undoManager.undo()
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["one", "two", "three"])
        undoManager.redo()
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["transcript 1", "edited meanwhile", "three"])
        undoManager.undo()
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["one", "two", "three"])
        #expect(!undoManager.canUndo)
    }

    /// Replaces the text of the pages with their transcripts and registers that as one action. (Not inside `act`: a group with nothing in it counts as something to undo.)
    private func replaceTexts(of pages: [Page], in state: NavigationState) async throws -> [PageTextReplacement] {
        var replaced: [(page: Page, previous: PageReading)] = []
        for page in pages {
            page.visionTranscript = "transcript \(page.pageNumber)"
            replaced.append((page, try await PageRecognitionService.restoreVisionText(page, isPartOfBatch: true)))
        }
        return state.registerTextReplacements(replaced, actionName: "Restore")
    }

    /// Every page of the group undone in its own editor: the window's next Undo is what was done before it, and not a group with nothing left in it.
    @Test func aBatchUndonePageByPageInTheEditorLeavesNothingToUndo() async throws {
        let document = Fixtures.makeProject(texts: ["one", "two", "three"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let (state, undoManager) = makeState(for: document)
        act(undoManager) { state.rotatePages([pages[2]], by: 90) }
        let earlier = undoManager.undoActionName
        let replacements = try await replaceTexts(of: Array(pages.prefix(2)), in: state)

        #expect(state.toggleFromEditor(replacements[0]))
        #expect(undoManager.undoActionName == "Restore")
        // The page that is left still goes through the group, cache and all.
        undoManager.undo()
        #expect(texts(of: document) == ["one", "two", "three"])
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["one", "two", "three"])
        undoManager.redo()
        #expect(texts(of: document) == ["one", "transcript 2", "three"])

        #expect(state.toggleFromEditor(replacements[1]))
        #expect(texts(of: document) == ["one", "two", "three"])
        #expect(undoManager.undoActionName == earlier && !undoManager.canRedo)
        undoManager.undo()
        #expect(pages[2].rotation == 0)

        // Done again in the editor: an action of its own.
        act(undoManager) { _ = state.toggleFromEditor(replacements[0]) }
        #expect(texts(of: document) == ["transcript 1", "two", "three"])
        undoManager.undo()
        #expect(texts(of: document) == ["one", "two", "three"])
    }

    /// Pages that are being read again when the project closes are registered a moment later. The window's undo manager is still there then, and doesn't keep its targets alive.
    @Test func whatEndsAfterTheProjectHasClosedIsNotRegistered() async throws {
        let document = Fixtures.makeProject(texts: ["one", "two", "three"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let (state, undoManager) = makeState(for: document)
        _ = try await replaceTexts(of: Array(pages.prefix(2)), in: state)
        #expect(undoManager.canUndo)

        state.forgetUndo()
        #expect(!undoManager.canUndo)
        _ = try await replaceTexts(of: Array(pages.prefix(2)), in: state)
        #expect(!undoManager.canUndo && !undoManager.canRedo)
    }

    // MARK: What Smart Separate can't take back

    /// Separating can't be undone, so Undo goes on to what was done before. The text of the whole spread must not land on its first half, nor the halves of an earlier separation come back beside the new ones.
    @Test func whatWasDoneToAScanBeforeItWasSeparatedIsNotUndone() async throws {
        let document = Fixtures.makeProject(texts: ["spread", "other", "third", "fourth"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let (state, undoManager) = makeState(for: document)
        act(undoManager) { state.deletePages([pages[3]], modelContext: container.mainContext) }
        _ = try await replaceTexts(of: Array(pages.prefix(2)), in: state)

        try separate(pages[0], insert("right", after: pages[0], in: document), in: document)
        pages[0].attributedText = NSAttributedString(string: "left")
        state.refreshPageOrder()
        state.forgetUndo(aboutSeparatedPage: pages[0].persistentModelID)

        // The other page of the group comes back, and so does the deleted one.
        undoManager.undo()
        #expect(texts(of: document) == ["left", "right", "other", "third"])
        undoManager.undo()
        #expect(texts(of: document) == ["left", "right", "other", "third", "fourth"])
        #expect(!undoManager.canUndo)
    }

    @Test func aRejoinIsNotUndoneOnceTheScanIsSeparatedAgain() throws {
        let document = Fixtures.makeProject(texts: ["left", "right", "after"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        try separate(pages[0], pages[1], in: document)
        let (state, undoManager) = makeState(for: document)
        var joined: Page?
        try act(undoManager) {
            let rejoined = try PageSeparationService.rejoin(pages[0], thumbnailData: nil, navigationState: state, context: container.mainContext)
            state.registerStructureChanges([rejoined.change], actionName: "Rejoin")
            joined = rejoined.survivor
        }
        let page = try #require(joined)
        #expect(undoManager.canUndo && document.unwrappedPages.count == 2)

        try separate(page, insert("new right", after: page, in: document), in: document)
        state.refreshPageOrder()
        state.forgetUndo(aboutSeparatedPage: page.persistentModelID)
        #expect(!undoManager.canUndo)
        #expect(document.unwrappedPages.count == 3)
    }

    // MARK: A group that can be undone only in part

    /// From the second of two rejoins on, everything is refused: undoing it, and doing the first again. (By pages that are missing here; a full disk refuses at the same place.) That must not go on by itself, and nothing may be lost from the group.
    @Test func aGroupRefusedHalfwayIsPutBackOnceAndCanBeUndoneLater() async throws {
        let context = container.mainContext
        let separated = ["a1", "a2", "b1", "b2"]
        let document = Fixtures.makeProject(texts: separated, in: context)
        let pages = Fixtures.sortedPages(of: document)
        try separate(pages[0], pages[1], in: document)
        try separate(pages[2], pages[3], in: document)
        let (state, undoManager) = makeState(for: document, isSyncing: true)
        try act(undoManager) {
            let changes = try [pages[0], pages[2]].map {
                try PageSeparationService.rejoin($0, thumbnailData: nil, navigationState: state, context: context).change
            }
            state.registerStructureChanges(changes, actionName: "Rejoin")
        }
        let joined = texts(of: document)
        #expect(joined.count == 2)

        state.pagesWereRewritten = { _ in
            state.pagesWereRewritten = nil
            document.totalPages += 1
        }
        undoManager.undo()
        let halfway = [joined[0], "b1", "b2"]
        #expect(texts(of: document) == halfway)
        for _ in 0..<100 where !undoManager.canUndo { await Task.yield() }
        var isAtRest = undoManager.canUndo && !undoManager.canRedo
        for _ in 0..<50 {
            await Task.yield()
            isAtRest = isAtRest && undoManager.canUndo && !undoManager.canRedo
        }
        try #require(isAtRest)
        #expect(texts(of: document) == halfway && undoManager.undoActionName == "Rejoin")

        // The answer goes on with the undo that was chosen, not with the step back.
        state.changePagesAnyway(try #require(state.incompleteProjectQuestion))
        #expect(texts(of: document) == separated)
        #expect(!undoManager.canUndo)
        undoManager.redo()
        #expect(texts(of: document) == joined)
        #expect(undoManager.canUndo && !undoManager.canRedo)
        undoManager.undo()
        #expect(texts(of: document) == separated)
    }

    // MARK: A store that can't be written

    /// Autosave tells nobody when it fails. What it does is post `willSave` and nothing after.
    @Test func aSaveOfTheContextsOwnThatFailsIsNoticed() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "autosave-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func open(allowsSave: Bool) throws -> ModelContainer {
            try ModelContainer(
                for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
                configurations: ModelConfiguration(url: folder.appending(path: "test.store"), allowsSave: allowsSave, cloudKitDatabase: .none)
            )
        }
        let writable = try open(allowsSave: true)
        Fixtures.makeProject(texts: ["one"], in: writable.mainContext)
        let readOnly = try open(allowsSave: false)
        let context = readOnly.mainContext
        context.autosaveEnabled = false
        let document = try #require(try context.fetch(FetchDescriptor<Document>()).first)
        let follower = StoreSaveStatus()
        follower.follow(context)
        // The status is the app's, and other tests look at it. A save of theirs that works can end the failure before it is seen here, so this is tried more than once.
        defer { container.mainContext.saveOrReport() }
        container.mainContext.saveOrReport()
        #expect(StoreSaveStatus.shared.failure == nil)

        document.name = "Changed"
        var wasNoticed = false
        for _ in 0..<100 where !wasNoticed {
            NotificationCenter.default.post(name: ModelContext.willSave, object: context)
            await Task.yield()
            wasNoticed = StoreSaveStatus.shared.failure != nil
        }
        #expect(wasNoticed)
    }

    /// Many images need room for all of them and to spare for one, not for twice their sum.
    @Test func theRoomToSpareDoesNotGrowWithTheNumberOfImages() throws {
        #expect(ModelContext.roomNeeded(forBytes: 6_000_000, largest: 6_000_000) == 16_000_000)
        #expect(ModelContext.roomNeeded(forBytes: 3_000_000_000, largest: 10_000_000) == 3_014_000_000)

        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        for (page, size) in zip(pages, [3000, 5000, 7000]) { page.imageData = Data(repeating: 1, count: size) }
        let capture = PageCapture(page: pages[0], imageData: Data(repeating: 2, count: 400), thumbnailData: nil, normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), pixelSize: CGSize(width: 10, height: 10), isDraft: false)
        container.mainContext.insert(capture)
        pages[0].captures?.append(capture)
        let other = pages.prefix(2).reduce(0) { $0 + Int($1.storageBytes) } - 8400

        let record = PageArchiveService.record(of: Array(pages.prefix(2)), in: document)
        #expect(record.missingBytes(in: document) == (0, 0))
        let (state, _) = makeState(for: document)
        state.deletePages(Array(pages.prefix(2)), modelContext: container.mainContext)
        #expect(record.missingBytes(in: document) == (8400 + other, 5000))
    }

    /// The record reads the picture from the store and not from the page. `isUnsaved`: the page has another one by now than the store.
    @Test(arguments: [false, true]) func aDeletedPageComesBackWithThePictureItHad(isUnsaved: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "picture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // On disk, where a picture is a file of its own.
        let stored = try ModelContainer(
            for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
            configurations: ModelConfiguration(url: folder.appending(path: "test.store"), cloudKitDatabase: .none)
        )
        let context = stored.mainContext
        context.autosaveEnabled = false
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: context)
        let pages = Fixtures.sortedPages(of: document)
        var picture = Data(repeating: 3, count: 400_000)
        pages[1].imageData = picture
        try context.save()
        if isUnsaved {
            picture = Data(repeating: 4, count: 300_000)
            pages[1].imageData = picture
        }

        let record = PageArchiveService.record(of: [pages[1]], in: document)
        #expect(record.pages.first?.imageData == picture)
        #expect(record.storageBytes[pages[1].persistentModelID] == pages[1].storageBytes)

        document.recalculateStorageSize()
        let (state, undoManager) = makeState(for: document)
        act(undoManager) { state.deletePages([pages[1]], modelContext: context) }
        let afterDeletion = document.cachedStorageBytes
        document.recalculateStorageSize()
        #expect(document.cachedStorageBytes == afterDeletion)
        undoManager.undo()
        #expect(texts(of: document) == ["A", "B", "C"])
        #expect(Fixtures.sortedPages(of: document)[1].imageData == picture)
    }

    @Test func aStoreThatCannotBeWrittenStopsTheOperationBeforeItBegins() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rejoining-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func open(allowsSave: Bool) throws -> ModelContainer {
            try ModelContainer(
                for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
                configurations: ModelConfiguration(url: folder.appending(path: "test.store"), allowsSave: allowsSave, cloudKitDatabase: .none)
            )
        }
        // Both held for the whole test: a context doesn't keep its container alive.
        let writable = try open(allowsSave: true)
        let original = Fixtures.makeProject(texts: ["left", "right", "third", "after"], in: writable.mainContext)
        let originals = Fixtures.sortedPages(of: original)
        try separate(originals[0], originals[1], in: original)
        #expect(writable.mainContext.canBeWritten(with: original))
        #expect(writable.mainContext.hasRoom(forBytes: 1000))
        #expect(!writable.mainContext.hasRoom(forBytes: Int.max / 4))
        #expect(container.mainContext.hasRoom(forBytes: Int.max / 4))

        let readOnly = try open(allowsSave: false)
        let context = readOnly.mainContext
        let document = try #require(try context.fetch(FetchDescriptor<Document>()).first)
        let pages = Fixtures.sortedPages(of: document)
        let (state, undoManager) = makeState(for: document)

        #expect(throws: PageSeparationError.self) {
            try PageSeparationService.rejoin(pages[0], thumbnailData: nil, navigationState: state, context: context)
        }
        #expect(texts(of: document) == ["left", "right", "third", "after"])
        #expect(pages[0].sharedScan != nil && pages[0].sharedScan === pages[1].sharedScan)

        // An undo that can't be carried out now can be later.
        var message: String?
        state.structureChangeFailed = { message = $0 }
        act(undoManager) { state.deletePages([pages[2]], modelContext: context) }
        undoManager.undo()
        #expect(message != nil && texts(of: document) == ["left", "right", "after"])
        container.mainContext.saveOrReport() // The status is the app's, and other tests look at it.
        for _ in 0..<100 where !undoManager.canUndo { await Task.yield() }
        #expect(undoManager.canUndo && !undoManager.canRedo)
        #expect(undoManager.undoActionName == String(localized: "Delete Page"))
    }
}
