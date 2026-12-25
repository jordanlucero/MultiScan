//
//  PageRowTests.swift
//  MultiScanTests
//
//  What is known about pages without loading them: `PageRow`, read by columns or by SwiftData, with the same result; and the figures of Home's cards, which follow what is saved here and elsewhere.
//

import Foundation
import Observation
import SwiftData
import SwiftUI
import Testing
@testable import MultiScan

// SwiftUI has a `Document` too.
private typealias Document = MultiScan.Document

@Suite("Page rows and project figures")
struct PageRowTests {
    /// A store in a file: Core Data can't read one that is only in memory.
    private final class Store {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let container: ModelContainer

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            container = try ModelContainer(
                for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
                configurations: ModelConfiguration(url: folder.appending(path: "test.store"), cloudKitDatabase: .none)
            )
        }

        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    /// Three projects with everything a row has.
    private func fill(_ context: ModelContext) throws -> [Document] {
        let projects = (0..<3).map { Fixtures.makeProject(named: "Project \($0)", texts: (0..<5).map { "text \($0)" }, in: context) }
        for (index, page) in projects[0].sortedPages.enumerated() {
            page.isDone = index.isMultiple(of: 2)
            page.lastModified = Date(timeIntervalSinceReferenceDate: 800_000_000 + Double(index) * 1.25)
            page.originalFileName = "scan \(index).jpg"
            page.printedNumber = ["iv", "v", nil, "1", "2"][index]
            page.printedNumberOrigin = index == 3 ? .byHand : .detected
            page.thumbnailData = Data(count: 30_000)
        }
        projects[0].sortedPages[1].sectionTitle = "The Harbour"
        projects[0].usesDetectedPageNumbers = true
        projects[1].sortedPages[2].recognitionState = .pending
        projects[1].sortedPages[2].plainTextUpdatedAt = nil
        try context.save()
        return projects
    }

    // MARK: Rows

    @Test func readingByColumnsGivesWhatSwiftDataGives() throws {
        let store = try Store()
        let projects = try fill(store.container.mainContext)
        #expect(StoreColumns.of(store.container) != nil, "the workaround must be what is tested")

        for project in projects {
            let columns = try #require(PageRow.rows(ofProject: project.persistentModelID, uuid: project.uuid, in: store.container, readsColumns: true))
            let models = try #require(PageRow.rows(ofProject: project.persistentModelID, uuid: project.uuid, in: store.container, readsColumns: false))
            #expect(columns.count == 5)
            #expect(Set(columns) == Set(models))
            #expect(Set(columns) == Set(project.unwrappedPages.map(PageRow.init)))
        }
        let all = try #require(PageRow.rowsByProject(in: store.container, readsColumns: true)).mapValues(Set.init)
        #expect(try all == #require(PageRow.rowsByProject(in: store.container, readsColumns: false)).mapValues(Set.init))
        #expect(Set(all.keys) == Set(projects.compactMap(\.uuid)))
    }

    @Test func rowsFollowWhatIsSaved() throws {
        let store = try Store()
        let context = store.container.mainContext
        let project = try fill(context)[1]
        func rows() throws -> [PageRow] {
            try #require(PageRow.rows(ofProject: project.persistentModelID, uuid: project.uuid, in: store.container, readsColumns: true)).inPageOrder()
        }
        #expect(try rows().map(\.isDone) == [false, false, false, false, false])

        project.sortedPages[0].isDone = true
        #expect(try rows().map(\.isDone) == [false, false, false, false, false], "not saved yet")
        try context.save()
        #expect(try rows().map(\.isDone) == [true, false, false, false, false])

        // Another device.
        let elsewhere = ModelContext(store.container)
        let id = project.persistentModelID
        let page = try #require(try elsewhere.fetch(FetchDescriptor<Page>(predicate: Page.isPage(ofProject: id), sortBy: [SortDescriptor(\.pageNumber)])).last)
        elsewhere.delete(page)
        try elsewhere.save()
        #expect(try rows().map(\.pageNumber) == [1, 2, 3, 4])
    }

    /// The names of the pages come out the same from the rows as from the pages: search results and Spotlight show the one, the page lists the other.
    @Test(arguments: [true, false]) func pagesAreCalledTheSameByTheirRows(detected: Bool) throws {
        let store = try Store()
        let context = store.container.mainContext
        let project = try fill(context)[0]
        if !detected {
            project.usesDetectedPageNumbers = false
            project.printedNumbering = ResolvedPrintedNumbering.simple(startPage: 3, startValue: 1, frontMatter: .roman).anchored(to: project.sortedPages)
        }
        try context.save()
        let rows = try #require(PageRow.rows(ofProject: project.persistentModelID, uuid: project.uuid, in: store.container))
        #expect(project.pageLabels(of: rows.shuffled()) == project.pageLabels())
        #expect(project.pageLabels().printed.isEmpty == false)
    }

    // MARK: Which pages belong to a project

    /// The condition every fetch of a project's pages uses, with a page in the context that has no project and isn't saved: written without the check for `nil`, the fetch throws.
    @Test func aPageWithoutAProjectIsNobodys() throws {
        let store = try Store()
        let context = store.container.mainContext
        let projects = try fill(context)
        context.insert(Page(pageNumber: 9, text: "nobody's", imageData: nil))
        let mine = Page(pageNumber: 6, text: "not saved yet", imageData: nil)
        context.insert(mine)
        mine.document = projects[0]

        let found = try context.fetch(FetchDescriptor<Page>(predicate: Page.isPage(ofProject: projects[0].persistentModelID)))
        #expect(found.map(\.pageNumber).sorted() == [1, 2, 3, 4, 5, 6])
        #expect(projects[0].lightweightPages().count == 6)
    }

    @Test func aProjectIsAwaitingPagesUntilTheyAreHere() throws {
        let store = try Store()
        let context = store.container.mainContext
        let project = try fill(context)[0]
        #expect(!project.isAwaitingCloudData)
        project.totalPages = 6
        #expect(project.isAwaitingCloudData)
        let sixth = Page(pageNumber: 6, text: "", imageData: nil)
        context.insert(sixth)
        sixth.document = project
        #expect(!project.isAwaitingCloudData, "a page that isn't saved yet is here")
        sixth.splitPosition = 1
        #expect(project.isAwaitingCloudData, "half of a scan, without the scan")
        let scan = SharedScan(imageData: Data([1]), originalFileName: nil, document: project)
        context.insert(scan)
        sixth.sharedScan = scan
        #expect(!project.isAwaitingCloudData)
    }

    // MARK: Home's list and figures

    /// Waits for something that happens in a turn of its own.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test func theFiguresOfACardFollowItsProject() async throws {
        let store = try Store()
        let context = store.container.mainContext
        let projects = try fill(context)
        let library = ProjectLibrary.library(on: context)
        library.homeAppeared()
        #expect(library === ProjectLibrary.library(on: context))

        let figures = library.figures(of: projects[0])
        let other = library.figures(of: projects[1])
        #expect(figures.values.reviewedPageCount == 3)
        #expect(figures.values.newestPage == projects[0].sortedPages[4].persistentModelID)
        #expect(figures.lastModifiedDate(of: projects[0]) == projects[0].lastModifiedDate)

        // Here: at once, and only the project it was about.
        nonisolated(unsafe) var otherChanged = false
        withObservationTracking { _ = other.values } onChange: { otherChanged = true }
        projects[0].sortedPages[1].isDone = true
        projects[0].sortedPages[1].lastModified = Date(timeIntervalSinceReferenceDate: 800_001_000)
        try context.save()
        #expect(figures.values.reviewedPageCount == 4)
        #expect(figures.values.newestPage == projects[0].sortedPages[1].persistentModelID)
        #expect(!otherChanged)

        // Elsewhere: a moment later.
        let elsewhere = ModelContext(store.container)
        let id = projects[1].persistentModelID
        try elsewhere.fetch(FetchDescriptor<Page>(predicate: Page.isPage(ofProject: id))).forEach { $0.isDone = true }
        try elsewhere.save()
        #expect(await eventually { other.values.reviewedPageCount == 5 })
        #expect(figures.values.reviewedPageCount == 4)

        // With Home gone nothing is looked up, and the next one to ask gets what is true.
        library.homeDisappeared()
        projects[0].unwrappedPages.forEach { $0.isDone = false }
        try context.save()
        #expect(figures.values.reviewedPageCount == 4)
        #expect(library.figures(of: projects[0]).values.reviewedPageCount == 0)
    }

    /// Every kind of thing the app saves, with Home's figures there to be updated: the record of this device at launch, an illustration, a scan.
    @Test func savingWhatIsNotAPageIsNoTrouble() throws {
        let store = try Store()
        let context = store.container.mainContext
        let project = try fill(context)[0]
        let library = ProjectLibrary.library(on: context)
        library.homeAppeared()
        #expect(library.figures(of: project).values.reviewedPageCount == 3)

        #expect(SchemaValidationService.recordThisDevice(in: context))
        #expect(SchemaValidationService.recordThisDevice(in: context))
        let scan = SharedScan(imageData: Data([1]), originalFileName: nil, document: project)
        context.insert(scan)
        let capture = PageCapture(page: project.sortedPages[0], imageData: Data([1]), thumbnailData: nil, normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), pixelSize: CGSize(width: 10, height: 10), isDraft: true)
        context.insert(capture)
        try context.save()
        context.delete(capture)
        context.delete(scan)
        try context.save()
        #expect(library.figures(of: project).values.reviewedPageCount == 3)
    }

    /// Many things here date a project, which writes its whole row. An object that doesn't know what another device has changed would take it back.
    @Test func projectsKnowWhatWasChangedElsewhere() async throws {
        let store = try Store()
        let project = try fill(store.container.mainContext)[1]
        let library = ProjectLibrary.library(on: store.container.mainContext)
        try Self.rename(project, to: "Renamed elsewhere", in: store.container)
        #expect(await eventually { project.name == "Renamed elsewhere" })
        withExtendedLifetime(library) {}

        project.lastModified = Date()
        try store.container.mainContext.save()
        let name = try ModelContext(store.container).fetch(FetchDescriptor<Document>()).map(\.name)
        #expect(name.contains("Renamed elsewhere"))
    }

    private static func rename(_ project: Document, to name: String, in container: ModelContainer) throws {
        let (elsewhere, id) = (ModelContext(container), project.persistentModelID)
        try #require(try elsewhere.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.persistentModelID == id })).first).name = name
        try elsewhere.save()
    }

    #if os(macOS)
    @Observable
    final class Downloads {
        var isRunning = false
        var count = 0
    }

    /// A card, as far as this is about it: shows a project's name, beside the view that follows the downloads.
    private struct Card: View {
        final class Shown { var name = "" }
        let project: Document
        let shown: Shown
        let downloads: Downloads

        var body: some View {
            let _ = shown.name = project.name
            Text(project.name).background { Follower(downloads: downloads) }
        }

        struct Follower: View {
            let downloads: Downloads
            var body: some View { DownloadFollower(isDownloading: downloads.isRunning, downloadCount: downloads.count) }
        }
    }

    /// The change is in the store before the download is over, and after a short one before any view has heard of it.
    @Test("A name given on another device reaches the views", .timeLimit(.minutes(1)), arguments: [false, true])
    func aDownloadIsShown(isShort: Bool) async throws {
        let store = try Store()
        let project = try fill(store.container.mainContext)[1]
        let (shown, downloads) = (Card.Shown(), Downloads())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: Card(project: project, shown: shown, downloads: downloads).modelContainer(store.container))
        window.contentView = view
        #expect(await eventually { view.layoutSubtreeIfNeeded(); return shown.name == "Project 1" })

        downloads.count += 1
        if !isShort {
            downloads.isRunning = true
            try await Task.sleep(for: .milliseconds(300))
        }
        try Self.rename(project, to: "Renamed elsewhere", in: store.container)
        downloads.isRunning = false
        #expect(await eventually { view.layoutSubtreeIfNeeded(); return shown.name == "Renamed elsewhere" })
    }
    #endif

    @Test func theListOfProjectsFollowsTheStore() async throws {
        let store = try Store()
        let context = store.container.mainContext
        _ = try fill(context)
        let library = ProjectLibrary.library(on: context)
        #expect(library.projects.map(\.name) == ["Project 2", "Project 1", "Project 0"])

        // A new one is there in the same turn: its card takes the place of the import's placeholder.
        let new = Fixtures.makeProject(named: "New", texts: ["one"], in: context)
        try context.save()
        #expect(library.projects.first === new)

        // Saving anything else leaves the list alone.
        nonisolated(unsafe) var changed = false
        withObservationTracking { _ = library.projects } onChange: { changed = true }
        new.name = "Renamed"
        new.sortedPages[0].isDone = true
        try context.save()
        #expect(!changed)

        context.delete(new)
        try context.save()
        #expect(library.projects.map(\.name) == ["Project 2", "Project 1", "Project 0"])

        // Deleted on another device.
        let elsewhere = ModelContext(store.container)
        elsewhere.delete(try #require(try elsewhere.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.name == "Project 1" })).first))
        try elsewhere.save()
        #expect(await eventually { library.projects.map(\.name) == ["Project 2", "Project 0"] })
    }

    // MARK: Search

    @Test func aSearchNobodyWaitsForIsGivenUp() async throws {
        let store = try Store()
        _ = try fill(store.container.mainContext)
        let search = ProjectStore(modelContainer: store.container)
        #expect(await search.search(term: "text").pages.count == 15)

        let outdated = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await search.search(term: "text")
        }
        #expect(await outdated.value.isEmpty)
    }
}
