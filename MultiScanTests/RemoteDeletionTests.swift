//
//  RemoteDeletionTests.swift
//  MultiScanTests
//
//  Pages and projects that another device deletes while something here is still working on them. The deletion is in the store, and the objects held here go on looking alive (ModelLiveness.swift). A second context on the same store stands in for the other device.
//
//  In the app's own store such a mistake ends in a crash: the image or text of a deleted page is read from a file that is gone. A store in memory has no such files, and only what hasn't been loaded at all ends the app there. So most of these tests look at what is done with the page instead.
//
//  An import also meets pages that another device has *changed*: the objects held here don't learn of that either, and saving them would put the old text back.
//

import CoreGraphics
import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import MultiScan

// SwiftUI has a `Document` too.
private typealias Document = MultiScan.Document

/// Deletes `model` the way a change from iCloud does: its context isn't told.
private func deleteElsewhere<Model: PersistentModel>(_ model: Model) throws {
    let container = try #require(model.modelContext?.container)
    let id = model.persistentModelID
    let elsewhere = ModelContext(container)
    let copy = try #require(try elsewhere.fetch(FetchDescriptor<Model>(predicate: #Predicate { $0.persistentModelID == id })).first)
    elsewhere.delete(copy)
    try elsewhere.save()
    try #require(model.isLive && !model.existsInStore)
}

/// Reads `page` and corrects its text the way another device does: the context of `page` isn't told.
private func correctElsewhere(_ page: Page, to text: String) throws {
    // Has the page object load its text, as it has in an open project. Only what was loaded can be out of date.
    try #require(page.plainText != text)
    let elsewhere = ModelContext(try #require(page.modelContext?.container))
    let id = page.persistentModelID
    let copy = try #require(try elsewhere.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.persistentModelID == id })).first)
    copy.attributedText = NSAttributedString(string: text)
    copy.recognitionState = .recognized
    try elsewhere.save()
    try #require(page.plainText != text)
}

/// The texts of the project's pages as they are in the store.
private func storedTexts(of document: Document) throws -> [String] {
    let id = document.persistentModelID
    let context = ModelContext(try #require(document.modelContext?.container))
    let stored = try #require(try context.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.persistentModelID == id })).first)
    return stored.sortedPages.map(\.plainText)
}

@Suite("Deleted by another device")
struct RemoteDeletionTests {
    private let container = Fixtures.container()

    @Test func anExportHasWhatIsStillThere() async throws {
        let document = Fixtures.makeProject(texts: ["one", "two", "three"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let captures = [Data([1]), Data([2])].map {
            PageCapture(page: pages[2], imageData: $0, thumbnailData: nil, normalizedRect: .zero, pixelSize: .zero, isDraft: false)
        }
        for capture in captures {
            container.mainContext.insert(capture)
            pages[2].captures?.append(capture)
        }
        try container.mainContext.save()
        #expect(TextExporter.snapshots(for: document).map(\.captures.count) == [0, 0, 2])

        try deleteElsewhere(pages[1])
        try deleteElsewhere(captures[0])
        let snapshots = TextExporter.snapshots(for: document)
        #expect(snapshots.map(\.plainText) == ["one", "three"])
        #expect(snapshots.last?.captures.map(\.id) == [try #require(captures[1].uuid)])
    }

    /// Opened from Home, where nothing follows the project's changes.
    @Test func theDigestHasTheIllustrationsThatAreStillThere() throws {
        let document = Fixtures.makeProject(texts: ["one", "two"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let captures = [pages[0], pages[1], pages[1]].map { page in
            let capture = PageCapture(page: page, imageData: Data([1]), thumbnailData: nil, normalizedRect: .zero, pixelSize: .zero, isDraft: false)
            container.mainContext.insert(capture)
            page.captures?.append(capture)
            return capture
        }
        try container.mainContext.save()
        #expect(Set(DigestView.illustrations(of: document).map(\.uuid)) == Set(captures.map(\.uuid)))

        try deleteElsewhere(pages[0])
        try deleteElsewhere(captures[1])
        #expect(DigestView.illustrations(of: document).map(\.uuid) == [captures[2].uuid])

        try deleteElsewhere(document)
        #expect(DigestView.illustrations(of: document).isEmpty)
    }

    /// Home goes on showing a project until its list is fetched again, and reads the pages whenever a card is drawn.
    @Test func homeCanStillDrawAProjectThatIsGone() throws {
        let id = Fixtures.makeProject(texts: ["one", "two", "three"], in: container.mainContext).persistentModelID
        // A context that knows which pages there are and has read none of them, as after a launch.
        let home = ModelContext(container)
        let document = try #require(try home.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.persistentModelID == id })).first)
        try #require(document.pages?.count == 3)

        let elsewhere = ModelContext(container)
        let second = try #require(try elsewhere.fetch(FetchDescriptor<Page>(predicate: #Predicate { $0.pageNumber == 2 })).first)
        elsewhere.delete(second)
        try elsewhere.save()
        #expect(document.lightweightPages().map(\.pageNumber).sorted() == [1, 3])
        #expect(document.lastModifiedPage != nil)

        try deleteElsewhere(document)
        #expect(document.lightweightPages().isEmpty)
        #expect(document.lastModifiedPage == nil)
        #expect(document.lastModifiedDate == [document.lastModified, document.createdAt].compactMap(\.self).max())
    }

    /// A list, or the card on Home, goes on showing the page until it is drawn again without it. Reading the thumbnail then would end the app, and the test with it.
    @Test func theThumbnailOfAPageThatIsGoneIsNotRead() throws {
        let id = try #require(Fixtures.makeProject(texts: ["one"], in: container.mainContext).unwrappedPages.first).persistentModelID
        let home = ModelContext(container)
        let page = try #require(home.model(for: id) as? Page)
        try deleteElsewhere(page)
        let renderer = ImageRenderer(content: PageThumbnailImage(page: page).frame(width: 20, height: 20))
        _ = renderer.cgImage
        #expect(!page.existsInStore)
    }

    @Test func aPageThatIsGoneIsNotLookedAtOrRewritten() async throws {
        let document = Fixtures.makeProject(texts: ["one", "two"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[1]
        page.visionTranscript = "as read"
        try container.mainContext.save()
        try deleteElsewhere(page)

        #expect(try await PageSeparationService.candidate(for: page) == nil)
        await #expect(throws: PageSeparationError.pageUnavailable) { try await PageRecognitionService.restoreVisionText(page) }
        #expect(page.plainText == "two")
    }

    @Test func namesForAChapterComeFromThePagesThatAreThere() throws {
        let document = Fixtures.makeProject(texts: ["Opening", "Deleted", "Following"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        try deleteElsewhere(pages[1])
        #expect(try #require(ChapterTitleSuggester.evidence(forChapterStartingAt: pages[0])).dossier.followingPageText == "Following")
        #expect(ChapterTitleSuggester.evidence(forChapterStartingAt: pages[1]) == nil)
    }

    @Test func aProjectThatIsGoneIsNotAnalyzed() async throws {
        let document = Fixtures.makeProject(texts: ["The Book\nOne\n1", "The Book\nTwo\n2", "The Book\nThree\n3"], in: container.mainContext)
        #expect(await SmartCleanupModel(document: document).structure() != nil)
        try deleteElsewhere(document)
        #expect(await SmartCleanupModel(document: document).structure() == nil)
    }
}

/// The store is the hosted app's, in memory, because that is where imports go.
@Suite("Deleted or changed by another device during an import", .serialized)
struct RemoteDeletionDuringImportTests {
    private var context: ModelContext { AppModelContainer.shared.mainContext }

    /// What happens elsewhere, once, at the moment a test chooses.
    private final class Elsewhere {
        var change: (() throws -> Void)?

        func pageIsBeingRead() {
            guard let change else { return }
            self.change = nil
            do { try change() } catch { Issue.record(error) }
        }
    }

    private func scans(_ count: Int) -> [(data: Data, fileName: String)] {
        let data = Fixtures.jpegData(Fixtures.scanImage(width: 120, height: 160, columns: []))
        return (1...count).map { (data, "new-\($0).jpg") }
    }

    @Test("The import ends when its project is gone", .timeLimit(.minutes(2)))
    func anImportEndsWithItsProject() async throws {
        let document = Fixtures.makeProject(named: "Gone \(UUID().uuidString.prefix(8))", texts: ["one"], in: context)
        let elsewhere = Elsewhere()
        var pagesBegun = 0
        let pipeline = ProjectImportPipeline(notePageBeingRead: { page, _, _ in
            guard page != nil else { return }
            pagesBegun += 1
            elsewhere.pageIsBeingRead()
        })
        elsewhere.change = { try deleteElsewhere(document) }

        await #expect(throws: CancellationError.self) {
            try await pipeline.addPages(to: document, engine: EngineChoice(configuration: .default)) { scans(3) }
        }
        #expect(pagesBegun == 1)
        #expect(pipeline.notices.isEmpty)
        #expect(!pipeline.hasImportWork(document))
    }

    @Test("A page that is gone is passed over", .timeLimit(.minutes(2)))
    func anImportGoesOnWithoutAPage() async throws {
        let document = Fixtures.makeProject(named: "One page less \(UUID().uuidString.prefix(8))", texts: ["one"], in: context)
        defer {
            context.delete(document)
            try? context.save()
        }
        let elsewhere = Elsewhere()
        let pipeline = ProjectImportPipeline(notePageBeingRead: { page, _, _ in if page != nil { elsewhere.pageIsBeingRead() } })
        elsewhere.change = { try deleteElsewhere(Fixtures.sortedPages(of: document)[2]) }

        try await pipeline.addPages(to: document, engine: EngineChoice(configuration: .default)) { scans(3) }
        #expect(Fixtures.sortedPages(of: document).map(\.originalFileName) == ["page-1.jpg", "new-1.jpg", "new-3.jpg"])
        #expect(document.totalPages == 3)
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.count == 3)
        // Not one of the pages that couldn't be read.
        #expect(pipeline.notices.isEmpty)
    }

    /// The second page of a separated scan moves every page after it, and saving a page writes its text too.
    @Test("Making room for a separated scan keeps a correction made elsewhere", .timeLimit(.minutes(2)))
    func separatingKeepsACorrection() async throws {
        let document = Fixtures.makeProject(named: "Corrected behind \(UUID().uuidString.prefix(8))", texts: ["one", "two"], in: context)
        defer {
            context.delete(document)
            try? context.save()
        }
        let first = try #require(Fixtures.sortedPages(of: document).first)
        let last = try #require(Fixtures.sortedPages(of: document).last)
        let elsewhere = Elsewhere()
        // Once the scan has been read, right before it is separated: after any wait the app under test has noticed the change by itself (Home watches the projects).
        let pipeline = ProjectImportPipeline(notePageBeingRead: { page, _, _ in if page == nil { elsewhere.pageIsBeingRead() } })
        elsewhere.change = { try correctElsewhere(last, to: "two, corrected") }

        var separating = OCREngineConfiguration.default
        separating.smartSeparateEnabled = true
        let answer = separating
        let spread = Fixtures.jpegData(Fixtures.spreadImage())
        try await pipeline.addPages(
            to: document, insertion: PageInsertion(.after, first), engine: EngineChoice(decidesSmartSeparate: true) { answer }
        ) { [(data: spread, fileName: "spread.jpg")] }

        #expect(Fixtures.sortedPages(of: document).map(\.splitPosition) == [0, 1, 2, 0])
        #expect(try storedTexts(of: document).last == "two, corrected")
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.last?.plainText == "two, corrected")
    }

    @Test("A page that was read and corrected elsewhere before its turn is left alone", .timeLimit(.minutes(2)))
    func aPageReadElsewhereIsNotReadAgain() async throws {
        let document = Fixtures.makeProject(named: "Read elsewhere \(UUID().uuidString.prefix(8))", texts: ["one"], in: context)
        defer {
            context.delete(document)
            try? context.save()
        }
        let elsewhere = Elsewhere()
        let pipeline = ProjectImportPipeline(notePageBeingRead: { page, _, _ in if page != nil { elsewhere.pageIsBeingRead() } })
        elsewhere.change = { try correctElsewhere(Fixtures.sortedPages(of: document)[2], to: "corrected") }

        try await pipeline.addPages(to: document, engine: EngineChoice(configuration: .default)) { scans(3) }
        #expect(try storedTexts(of: document) == ["one", "", "corrected", ""])
        #expect(Fixtures.sortedPages(of: document).map(\.recognitionState) == [.recognized, .empty, .recognized, .empty])
    }

    /// Stands in for a model that takes its time.
    private nonisolated struct SlowModel: PageTranscribing {
        let modelName = "slow"
        let whileReading: @MainActor @Sendable () -> Void

        func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
            await whileReading()
            return "as the model reads it"
        }
    }

    /// The page has its layout by then. Kept unsaved, that would hide the correction.
    @Test("A page corrected elsewhere while the model reads it keeps the correction", .timeLimit(.minutes(2)))
    func theModelsAnswerDoesNotReplaceACorrectionFromElsewhere() async throws {
        let document = Fixtures.makeProject(named: "Read by a model \(UUID().uuidString.prefix(8))", texts: ["one"], in: context)
        defer {
            context.delete(document)
            try? context.save()
        }
        let elsewhere = Elsewhere()
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in SlowModel { elsewhere.pageIsBeingRead() } })
        elsewhere.change = { try correctElsewhere(Fixtures.sortedPages(of: document)[1], to: "corrected") }

        var configuration = OCREngineConfiguration.default
        configuration.kind = .modelServer
        configuration.serverModelID = "slow"
        try await pipeline.addPages(to: document, engine: EngineChoice(configuration: configuration)) { scans(1) }
        #expect(try storedTexts(of: document) == ["one", "corrected"])
        // The change was made: the model was asked.
        #expect(elsewhere.change == nil)
    }
}
