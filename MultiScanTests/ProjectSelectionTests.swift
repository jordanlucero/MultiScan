//
//  ProjectSelectionTests.swift
//  MultiScanTests
//
//  Selecting several projects on Home and what is done with them together: what a click or tap does on each platform's terms, the drag across the cards, the hit-testing behind selection rectangles — and the two operations with data at stake: **combining projects** (pages moved in order, nothing lost, the emptied projects gone, numbering, scans, cache and storage figure carried over; also against a store on disk) and **exporting several** (a file each, or one file).
//

import Foundation
import SwiftData
import Testing
import CoreGraphics
@testable import MultiScan

@Suite("Project selection")
struct ProjectSelectionTests {
    let container = Fixtures.container()

    private func makeContext(_ names: [String]) -> (HomeSelectionContext, [Document]) {
        let documents = names.map { Fixtures.makeProject(named: $0, texts: ["\($0) text"], in: container.mainContext) }
        let context = HomeSelectionContext(selection: ProjectSelection(), documents: documents, geometry: ProjectGridGeometry(), actions: ProjectSelectionActions())
        return (context, documents)
    }

    private func ids(_ documents: [Document]) -> Set<PersistentIdentifier> {
        Set(documents.map(\.persistentModelID))
    }

    #if os(macOS)
    @Test func clickSelectsAndModifiersBuildASelection() {
        let (home, documents) = makeContext(["A", "B", "C", "D"])

        home.choose(documents[1], modifiers: [])
        #expect(home.selection.ids == ids([documents[1]]))
        #expect(!home.selection.isSelecting)

        // A plain click replaces the selection.
        home.choose(documents[2], modifiers: [])
        #expect(home.selection.ids == ids([documents[2]]))

        // ⌘ adds and takes out.
        home.choose(documents[0], modifiers: .command)
        #expect(home.selection.ids == ids([documents[0], documents[2]]))
        home.choose(documents[2], modifiers: .command)
        #expect(home.selection.ids == ids([documents[0]]))

        // ⇧ selects through, from the last project clicked without it.
        home.choose(documents[1], modifiers: [])
        home.choose(documents[3], modifiers: .shift)
        #expect(home.selection.ids == ids(Array(documents[1...3])))
        #expect(home.selectedDocuments.map(\.name) == ["B", "C", "D"])
    }
    #else
    @Test func tapSelectsInSelectModeAndModifiersTurnItOn() {
        let (home, documents) = makeContext(["A", "B", "C", "D"])

        // ⌘-tap with a keyboard: Select mode comes on with the project selected.
        home.choose(documents[1], modifiers: .command)
        #expect(home.selection.isSelecting)
        #expect(home.selection.ids == ids([documents[1]]))

        // A tap in Select mode toggles.
        home.choose(documents[2], modifiers: [])
        #expect(home.selection.ids == ids([documents[1], documents[2]]))
        home.choose(documents[1], modifiers: [])
        #expect(home.selection.ids == ids([documents[2]]))

        // ⇧ selects through, from the last project tapped, and replaces what was selected.
        home.choose(documents[0], modifiers: .shift)
        #expect(home.selection.ids == ids(Array(documents[0...1])))

        home.selection.end()
        #expect(!home.selection.isSelecting)
        #expect(home.selection.isEmpty)
    }
    #endif

    @Test func selectionMenuIsForASelectedCardAmongSeveral() {
        let (home, documents) = makeContext(["A", "B", "C"])
        #expect(!home.showsSelectionMenu(for: documents[0]))

        home.selection.set([documents[0].persistentModelID])
        // One selected project (the Mac): its own menu.
        #expect(!home.showsSelectionMenu(for: documents[0]))

        home.selection.set(ids([documents[0], documents[1]]))
        #expect(home.showsSelectionMenu(for: documents[0]))
        #expect(!home.showsSelectionMenu(for: documents[2]))

        // In Select mode one selected project is a selection too.
        home.selection.begin()
        home.selection.set([documents[2].persistentModelID])
        #expect(home.showsSelectionMenu(for: documents[2]))
    }

    @Test func dragAcrossCardsSelectsOrDeselectsThrough() {
        let (_, documents) = makeContext(["A", "B", "C", "D", "E"])
        let order = documents.map(\.persistentModelID)

        // Begun on a project that wasn't selected: everything passed is added to what was selected.
        let adding = ProjectDragSelection(order: order, base: [order[4]], start: order[1])
        #expect(adding.isAdding)
        #expect(adding.selection(reaching: order[1]) == [order[1], order[4]])
        #expect(adding.selection(reaching: order[3]) == [order[1], order[2], order[3], order[4]])
        // Dragged back: what the drag no longer covers is as it was.
        #expect(adding.selection(reaching: order[2]) == [order[1], order[2], order[4]])
        // And backwards past where it began.
        #expect(adding.selection(reaching: order[0]) == [order[0], order[1], order[4]])

        // Begun on a selected project: the drag deselects.
        let removing = ProjectDragSelection(order: order, base: Set(order), start: order[3])
        #expect(!removing.isAdding)
        #expect(removing.selection(reaching: order[1]) == [order[0], order[4]])
    }

    @Test func gridGeometryAnswersRectanglesAndPoints() {
        let (_, documents) = makeContext(["A", "B", "C"])
        let order = documents.map(\.persistentModelID)
        let geometry = ProjectGridGeometry()
        geometry.setFrame(CGRect(x: 0, y: 0, width: 100, height: 150), for: order[0])
        geometry.setFrame(CGRect(x: 120, y: 0, width: 100, height: 150), for: order[1])
        geometry.setFrame(CGRect(x: 0, y: 170, width: 100, height: 150), for: order[2])
        for id in order { geometry.cardAppeared(id) }

        #expect(geometry.id(at: CGPoint(x: 130, y: 20)) == order[1])
        #expect(geometry.id(at: CGPoint(x: 110, y: 20)) == nil)

        // A rectangle dragged in either direction is the same rectangle.
        let rect = selectionRectangle(from: CGPoint(x: 150, y: 100), to: CGPoint(x: 90, y: 10))
        #expect(rect == CGRect(x: 90, y: 10, width: 60, height: 90))
        #expect(geometry.ids(intersecting: rect) == [order[0], order[1]])
        #expect(geometry.ids(intersecting: CGRect(x: 102, y: 0, width: 16, height: 400)).isEmpty)

        geometry.prune(to: [order[0]])
        #expect(geometry.ids(intersecting: CGRect(x: 0, y: 0, width: 500, height: 500)) == [order[0]])
    }

    /// The grid doesn't say where a card that has scrolled away would be now. Selected all the same, it would be deleted with the others, unseen.
    @Test func aCardThatHasScrolledAwayIsNotSelected() {
        let (_, documents) = makeContext(["A", "B"])
        let order = documents.map(\.persistentModelID)
        let geometry = ProjectGridGeometry()
        let everywhere = CGRect(x: 0, y: 0, width: 500, height: 500)
        geometry.setFrame(CGRect(x: 0, y: 0, width: 100, height: 150), for: order[0])
        geometry.setFrame(CGRect(x: 120, y: 0, width: 100, height: 150), for: order[1])
        for id in order { geometry.cardAppeared(id) }

        geometry.cardDisappeared(order[0])
        #expect(geometry.ids(intersecting: everywhere) == [order[1]])
        #expect(geometry.id(at: CGPoint(x: 10, y: 10)) == nil)

        // Back where it was: the grid doesn't report the frame again.
        geometry.cardAppeared(order[0])
        #expect(geometry.ids(intersecting: everywhere) == Set(order))

        // The grid scrolls while a rectangle is drawn: a card already in it stays in it, until the next one.
        geometry.beginTracking()
        geometry.cardDisappeared(order[1])
        #expect(geometry.ids(intersecting: everywhere) == Set(order))
        geometry.endTracking()
        #expect(geometry.ids(intersecting: everywhere) == [order[0]])
    }
}

@Suite("Combining projects")
struct ProjectCombineTests {
    let container = Fixtures.container()

    private func plainTexts(of document: Document) -> [String] {
        Fixtures.sortedPages(of: document).map(\.plainText)
    }

    private func projectCount(in context: ModelContext) throws -> Int {
        try context.fetchCount(FetchDescriptor<Document>())
    }

    @Test func pagesMoveInTheOrderGivenAndTheOtherProjectsGo() throws {
        let context = container.mainContext
        let a = Fixtures.makeProject(named: "A", texts: ["a1", "a2"], in: context)
        let b = Fixtures.makeProject(named: "B", texts: ["b1", "b2", "b3"], in: context)
        let c = Fixtures.makeProject(named: "C", texts: ["c1"], in: context)
        a.cachedStorageBytes = 1_000 + Int64(a.textExportCache?.count ?? 0)
        b.cachedStorageBytes = 2_000 + Int64(b.textExportCache?.count ?? 0)
        c.cachedStorageBytes = 300 + Int64(c.textExportCache?.count ?? 0)
        c.emoji = "📎"
        Fixtures.sortedPages(of: a)[1].sectionTitle = "A's chapter"
        Fixtures.sortedPages(of: a)[0].isDone = true
        try context.save()

        let pageIDs = [b, a, c].flatMap { Fixtures.sortedPages(of: $0).map(\.uuid) }
        let removed = [a.uuid, c.uuid]
        let targetID = b.uuid

        let outcome = try ProjectCombiner.combine([b, a, c], named: "  Everything  ", context: context)

        #expect(outcome.project === b)
        #expect(outcome.removedProjects == removed.compactMap { $0 })
        #expect(try projectCount(in: context) == 1)
        #expect(try context.fetchCount(FetchDescriptor<Page>()) == 6)

        // The first project stays what it was — its identity, its place — and holds every page, in order, each still the page it was.
        #expect(b.uuid == targetID)
        #expect(b.name == "Everything")
        #expect(b.totalPages == 6)
        #expect(plainTexts(of: b) == ["b1", "b2", "b3", "a1", "a2", "c1"])
        #expect(Fixtures.sortedPages(of: b).map(\.pageNumber) == Array(1...6))
        #expect(Fixtures.sortedPages(of: b).map(\.uuid) == pageIDs)
        #expect(Fixtures.sortedPages(of: b).allSatisfy { $0.document === b })
        // What was on the pages came along.
        #expect(Fixtures.sortedPages(of: b)[4].sectionTitle == "A's chapter")
        #expect(Fixtures.sortedPages(of: b)[3].isDone)
        // An emoji from a project that had one, when the first had none.
        #expect(b.emoji == "📎")
        #expect(SchemaValidationService.validateDocument(b).isEmpty)

        // The cache covers every page without having been rebuilt from them, and the export reads it.
        let cache = try #require(TextExportCacheService.loadFreshCache(from: b))
        #expect(cache.pages.map(\.plainText) == ["b1", "b2", "b3", "a1", "a2", "c1"])
        #expect(cache.pages.map(\.pageNumber) == Array(1...6))

        // The storage figure is the projects' together, with one cache instead of three.
        #expect(b.cachedStorageBytes == 3_300 + Int64(b.textExportCache?.count ?? 0))
    }

    @Test func aProjectWithoutACacheIsStillCombined() throws {
        let context = container.mainContext
        let a = Fixtures.makeProject(named: "A", texts: ["a1"], in: context)
        let b = Fixtures.makeProject(named: "B", texts: ["b1", "b2"], in: context)
        // No cache at all on one, and one the pages have moved on from on the other.
        a.textExportCache = nil
        let edited = Fixtures.sortedPages(of: b)[0]
        edited.attributedText = NSAttributedString(string: "b1 edited", attributes: [.font: PageTextStyle.storageFont])
        // (An edit in the same millisecond as the import can't be told from none.)
        edited.lastModified = Date().addingTimeInterval(5)
        try context.save()
        #expect(TextExportCacheService.loadFreshCache(from: b) == nil)

        try ProjectCombiner.combine([a, b], named: "", context: context)

        // An empty name keeps the first project's.
        #expect(a.name == "A")
        let cache = try #require(TextExportCacheService.loadFreshCache(from: a))
        #expect(cache.pages.map(\.plainText) == ["a1", "b1 edited", "b2"])
    }

    @Test func separatedPagesKeepTheScanTheyShare() throws {
        let context = container.mainContext
        let a = Fixtures.makeProject(named: "A", texts: ["a1"], in: context)
        let b = Fixtures.makeProject(named: "B", texts: ["left", "right"], in: context)
        let scan = SharedScan(imageData: Data([1, 2, 3, 4]), originalFileName: "spread.jpg", document: b)
        context.insert(scan)
        b.sharedScans?.append(scan)
        for (index, page) in Fixtures.sortedPages(of: b).enumerated() {
            page.sharedScan = scan
            page.splitPosition = index + 1
            page.imageCrop = CGRect(x: Double(index) * 0.5, y: 0, width: 0.5, height: 1)
        }
        let capture = PageCapture(page: Fixtures.sortedPages(of: b)[1], imageData: Data([9]), thumbnailData: nil, normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), pixelSize: CGSize(width: 10, height: 10))
        context.insert(capture)
        Fixtures.sortedPages(of: b)[1].captures?.append(capture)
        try context.save()

        try ProjectCombiner.combine([a, b], named: "A", context: context)

        // The scan belongs to the combined project now, and outlived the project it came from.
        #expect(try context.fetchCount(FetchDescriptor<SharedScan>()) == 1)
        #expect(a.unwrappedSharedScans.count == 1)
        #expect(scan.document === a)
        let pages = Fixtures.sortedPages(of: a)
        #expect(pages.map(\.plainText) == ["a1", "left", "right"])
        #expect(pages[1].sharedScan === scan && pages[2].sharedScan === scan)
        #expect(pages[2].sourceImageData == Data([1, 2, 3, 4]))
        #expect(pages[2].imageCrop == CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        #expect(pages[2].unwrappedCaptures.count == 1)
        #expect(try context.fetchCount(FetchDescriptor<PageCapture>()) == 1)
        #expect(!a.isAwaitingCloudData)
    }

    @Test func everyProjectKeepsItsOwnPageNumbers() throws {
        let context = container.mainContext
        let book = Fixtures.makeProject(named: "Book", texts: ["i", "ii", "1", "2"], in: context)
        let plates = Fixtures.makeProject(named: "Plates", texts: ["plate", "plate"], in: context)
        let appendix = Fixtures.makeProject(named: "Appendix", texts: ["A1", "A2", "A3"], in: context)
        // Book: Roman front matter from its first page, numbers from its third. Plates: no numbering. Appendix: numbers from its first page, the second marked unnumbered.
        book.printedNumbering = ResolvedPrintedNumbering.simple(startPage: 3, startValue: 1, frontMatter: .roman).anchored(to: Fixtures.sortedPages(of: book))
        PageNumbering.startNumbering(at: Fixtures.sortedPages(of: appendix)[0], style: .arabic, startValue: 1, in: appendix)
        PageNumbering.setUnnumbered(true, page: Fixtures.sortedPages(of: appendix)[1], in: appendix)
        try context.save()
        #expect(appendix.pageLabels().printed == [1: "1", 3: "2"])

        try ProjectCombiner.combine([book, plates, appendix], named: "Book", context: context)

        // Pages 1–4 as the book had them, the plates still without numbers (not 3 and 4), the appendix counting from 1 again around its unnumbered page.
        #expect(book.pageLabels().printed == [1: "i", 2: "ii", 3: "1", 4: "2", 7: "1", 9: "2"])
    }

    @Test func numberingOfAProjectThatIsNotFirstIsAnchoredToItsPages() {
        let first = [UUID(), UUID()]
        let second = [UUID(), UUID(), UUID()]
        let third = [UUID()]

        // None has numbering: none is made up.
        #expect(ProjectCombiner.combinedNumbering(of: [(nil, first), (nil, second)]) == nil)

        // Only the second has: "from the first page" becomes "from the second project's first page", and the first project's pages stay unnumbered in front of it.
        let fromFirstPage = PrintedNumberingPlan(ranges: [PrintedNumberingRange(startPageID: nil, style: .arabic, startValue: 5)])
        let onlySecond = ProjectCombiner.combinedNumbering(of: [(nil, first), (fromFirstPage, second), (nil, third)])
        #expect(onlySecond?.ranges.map(\.startPageID) == [second[0], third[0]])
        #expect(onlySecond?.ranges.map(\.style) == [.arabic, PrintedNumberingStyle.none])
        let positions = Dictionary(uniqueKeysWithValues: (first + second + third).enumerated().map { ($1, $0 + 1) })
        #expect(onlySecond?.resolved(positions: positions).labels(pageCount: 6) == [3: "5", 4: "6", 5: "7"])

        // A project whose numbering starts on its second page: its first page doesn't take up the count of the project before.
        let fromSecondPage = PrintedNumberingPlan(ranges: [PrintedNumberingRange(startPageID: second[1], style: .arabic, startValue: 1)])
        let both = ProjectCombiner.combinedNumbering(of: [(fromFirstPage, first), (fromSecondPage, second)])
        let labels = both?.resolved(positions: positions).labels(pageCount: 5)
        #expect(labels == [1: "5", 2: "6", 4: "1", 5: "2"])
    }

    @Test func whatCannotBeCombinedIsLeftAlone() throws {
        let context = container.mainContext
        let a = Fixtures.makeProject(named: "A", texts: ["a1"], in: context)
        let b = Fixtures.makeProject(named: "B", texts: ["b1"], in: context)

        #expect(throws: ProjectCombiner.CombineError.needsTwoProjects) {
            try ProjectCombiner.combine([a], named: "A", context: context)
        }
        // The same project twice is one project.
        #expect(throws: ProjectCombiner.CombineError.needsTwoProjects) {
            try ProjectCombiner.combine([a, a], named: "A", context: context)
        }

        // A project that says it has more pages than are here is still arriving from iCloud: its other pages would arrive for a project that is gone.
        b.totalPages = 4
        #expect(ProjectCombiner.obstacle(to: [a, b], isSyncing: true) == .downloading)
        // Without sync they aren't on their way, and waiting for them is no use.
        #expect(ProjectCombiner.obstacle(to: [a, b], isSyncing: false) == .incomplete)
        #expect(throws: ProjectCombiner.CombineError.blocked(.incomplete)) {
            try ProjectCombiner.combine([a, b], named: "A", context: context)
        }
        #expect(try projectCount(in: context) == 2)
        #expect(plainTexts(of: a) == ["a1"])
        #expect(plainTexts(of: b) == ["b1"])
    }

    /// The way a deletion on another device arrives: in the store, while the objects held here still look alive, pages and all. Pages moved into such a project would be gone with the next save.
    @Test(arguments: [0, 1])
    func aProjectDeletedElsewhereStopsTheCombination(index: Int) throws {
        let context = container.mainContext
        let projects = ["A", "B", "C"].map { Fixtures.makeProject(named: $0, texts: ["\($0)1", "\($0)2"], in: context) }
        let id = projects[index].persistentModelID
        // A change not saved yet must not make it look as if it were there.
        projects[index].emoji = "📎"

        let elsewhere = ModelContext(container)
        elsewhere.delete(try #require(try elsewhere.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.persistentModelID == id })).first))
        try elsewhere.save()
        #expect(projects[index].isLive)

        #expect(throws: ProjectCombiner.CombineError.projectDeleted) {
            try ProjectCombiner.combine(projects, named: "All", context: context)
        }
        let store = ModelContext(container)
        let left = try store.fetch(FetchDescriptor<Document>(sortBy: [SortDescriptor(\.name)]))
        #expect(left.map(\.name) == ["A", "B", "C"].filter { $0 != ["A", "B"][index] })
        #expect(left.allSatisfy { plainTexts(of: $0) == ["\($0.name)1", "\($0.name)2"] })
    }

    /// The user is told that nothing was combined. So the next save that works must not write it after all.
    @Test func aMoveThatCannotBeSavedIsTakenBack() throws {
        let context = container.mainContext
        let a = Fixtures.makeProject(named: "A", texts: ["a1", "a2"], in: context)
        let b = Fixtures.makeProject(named: "B", texts: ["b1", "b2"], in: context)
        b.emoji = "📎"
        b.cachedStorageBytes = 5_000
        PageNumbering.startNumbering(at: Fixtures.sortedPages(of: b)[1], style: .arabic, startValue: 7, in: b)
        let scan = SharedScan(imageData: Data([1, 2, 3, 4]), originalFileName: "spread.jpg", document: b)
        context.insert(scan)
        try context.save()

        #expect(throws: CocoaError.self) {
            try ProjectCombiner.combine([a, b], named: "Both", context: context) { _ in throw CocoaError(.fileWriteOutOfSpace) }
        }
        try context.save()

        let store = ModelContext(container)
        let projects = try store.fetch(FetchDescriptor<Document>(sortBy: [SortDescriptor(\.name)]))
        #expect(projects.map(\.name) == ["A", "B"])
        #expect(projects.map(\.totalPages) == [2, 2])
        #expect(projects.map(\.emoji) == [nil, "📎"])
        #expect(projects.map(\.cachedStorageBytes) == [0, 5_000])
        #expect(projects.map { plainTexts(of: $0) } == [["a1", "a2"], ["b1", "b2"]])
        #expect(projects.map { Fixtures.sortedPages(of: $0).map(\.pageNumber) } == [[1, 2], [1, 2]])
        #expect(projects.map { $0.pageLabels().printed } == [[:], [2: "7"]])
        #expect(projects.map(\.unwrappedSharedScans.count) == [0, 1])
        #expect(projects.allSatisfy { TextExportCacheService.loadFreshCache(from: $0)?.pages.count == 2 })
    }

    /// Against a store on disk, read back through a second container: what the cascade on a deleted project takes with it is decided by what was saved, and an in-memory store forgives more.
    @Test func combinedProjectIsWhatAStoreOnDiskHolds() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "combine-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func open() throws -> ModelContainer {
            try ModelContainer(
                for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
                configurations: ModelConfiguration(url: folder.appending(path: "store.sqlite"), cloudKitDatabase: .none)
            )
        }
        var targetID: UUID?
        do {
            let context = ModelContext(try open())
            Fixtures.makeProject(named: "One", texts: ["one 1", "one 2"], in: context).createdAt = Date(timeIntervalSince1970: 100)
            Fixtures.makeProject(named: "Two", texts: ["two 1", "two 2", "two 3"], in: context).createdAt = Date(timeIntervalSince1970: 200)
            try context.save()
        }
        do {
            // Projects as Home has them: fetched, their pages not loaded.
            let context = ModelContext(try open())
            let projects = ProjectCombiner.defaultOrder(try context.fetch(FetchDescriptor<Document>()))
            #expect(projects.map(\.name) == ["One", "Two"])
            targetID = projects[0].uuid
            try ProjectCombiner.combine(projects, named: "One and Two", context: context)
        }

        let context = ModelContext(try open())
        let projects = try context.fetch(FetchDescriptor<Document>())
        #expect(projects.count == 1)
        let combined = try #require(projects.first)
        #expect(combined.uuid == targetID)
        #expect(combined.name == "One and Two")
        #expect(try context.fetchCount(FetchDescriptor<Page>()) == 5)
        #expect(plainTexts(of: combined) == ["one 1", "one 2", "two 1", "two 2", "two 3"])
        #expect(Fixtures.sortedPages(of: combined).map(\.attributedText.string) == ["one 1", "one 2", "two 1", "two 2", "two 3"])
        #expect(SchemaValidationService.validateDocument(combined).isEmpty)
        #expect(TextExportCacheService.loadFreshCache(from: combined)?.pages.count == 5)
    }

    /// The scan object of a page separated earlier still has the image it was made with, and the move writes its whole row.
    @Test func aScanOptimizedOnAnotherDeviceStaysOptimized() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "combine-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try ModelContainer(
            for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
            configurations: ModelConfiguration(url: folder.appending(path: "store.sqlite"), cloudKitDatabase: .none)
        )
        let context = container.mainContext
        let a = Fixtures.makeProject(named: "A", texts: ["a1"], in: context)
        let b = Fixtures.makeProject(named: "B", texts: ["left", "right"], in: context)
        let scan = SharedScan(imageData: Data(repeating: 1, count: 2_000_000), originalFileName: "spread.jpg", document: b)
        context.insert(scan)
        for page in Fixtures.sortedPages(of: b) { page.sharedScan = scan }
        try context.save()
        #expect(scan.imageData?.count == 2_000_000)

        let elsewhere = ModelContext(container)
        try #require(elsewhere.fetch(FetchDescriptor<SharedScan>()).first).imageData = Data(repeating: 2, count: 1_500_000)
        try elsewhere.save()

        try ProjectCombiner.combine([a, b], named: "A", context: context)

        let stored = try #require(ModelContext(container).fetch(FetchDescriptor<SharedScan>()).first)
        #expect(stored.document?.name == "A")
        #expect(stored.imageData == Data(repeating: 2, count: 1_500_000))
    }
}

@Suite("Exporting several projects")
struct ProjectExportTests {
    let container = Fixtures.container()

    private var options: ExportOptions {
        var options = ExportOptions.simple(separatePages: false)
        options.includeChapterHeadings = true
        return options
    }

    @Test func aFileForEachProject() async {
        let context = container.mainContext
        let a = Fixtures.makeProject(named: "Notes", texts: ["alpha", "beta"], in: context)
        let b = Fixtures.makeProject(named: "notes", texts: ["gamma"], in: context)
        let empty = Document(name: "Empty")
        context.insert(empty)

        let results = await TextExporter.export([a, empty, b], options: options, combined: false)

        // A project with nothing to export makes no file; two of the same name (whatever the case) get names that differ.
        #expect(results.map(\.documentName) == ["Notes", "notes 2"])
        #expect(results.map(\.plainText) == ["alpha beta", "gamma"])
        #expect(results.map(\.pageCount) == [2, 1])
        #expect(results.allSatisfy { $0.rtfData != nil })
    }

    @Test func oneFileForAllInTheOrderGiven() async {
        let context = container.mainContext
        let a = Fixtures.makeProject(named: "Part One", texts: ["alpha", "beta"], in: context)
        let b = Fixtures.makeProject(named: "Part Two", texts: ["gamma"], in: context)
        Fixtures.sortedPages(of: b)[0].sectionTitle = "Chapter 3"

        let results = await TextExporter.export([b, a], options: options, combined: true)
        #expect(results.count == 1)
        let result = results[0]
        // Each project under its name, its chapters under that.
        #expect(result.plainText == "Part Two\nChapter 3\ngamma\n\nPart One\nalpha beta")
        #expect(result.pageCount == 3)
        #expect(result.documentName == [b.name, a.name].formatted(.list(type: .and)))

        // Without headings the projects simply follow one another, each from a new paragraph.
        var plain = options
        plain.includeChapterHeadings = false
        let flowing = await TextExporter.export([a, b], options: plain, combined: true)
        #expect(flowing.first?.plainText == "alpha beta\n\ngamma")
    }

    @Test func namesOfFilesAndOfACombinedFile() {
        #expect(TextExporter.uniqueNames(["A", "B", "a", "A", "A 2"]) == ["A", "B", "a 2", "A 3", "A 2 2"])
        #expect(TextExporter.combinedName(of: ["Ledger"]) == "Ledger")
        #expect(TextExporter.combinedName(of: ["Ledger", "Receipts"]) == ["Ledger", "Receipts"].formatted(.list(type: .and)))
        #expect(TextExporter.combinedName(of: ["Ledger", "Receipts", "Notes", "Index"]).hasPrefix("Ledger"))
        #expect(TextExporter.combinedName(of: []) == "")
    }
}
