//
//  ScanSeparationJobTests.swift
//  MultiScanTests
//
//  Separating the scans of a finished project as a job of the import pipeline (`ProjectImportPipeline.startSeparating`): what the project shows meanwhile, in which order things happen, and what is left when it is stopped or something goes wrong. In the hosted app's in-memory store, where the pipeline saves; each test has a queue of its own.
//

import CoreGraphics
import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Separating scans as a job", .timeLimit(.minutes(10)))
struct ScanSeparationJobTests {
    private var context: ModelContext { AppModelContainer.shared.mainContext }

    private static let spread = Fixtures.jpegData(Fixtures.spreadImage())

    /// Scans of facing pages with a page of text after each: scan 1, page 2, scan 3, page 4…
    private func makeProject(scans: Int) throws -> (document: Document, scans: [Page]) {
        let document = Fixtures.makeProject(texts: (0..<scans * 2).map { "text \($0 + 1)" }, in: context)
        let pages = Fixtures.sortedPages(of: document)
        let spreads = stride(from: 0, to: pages.count, by: 2).map { pages[$0] }
        for page in spreads { page.imageData = Self.spread }
        try context.save()
        document.recalculateStorageSize()
        try context.save()
        return (document, spreads)
    }

    private func candidates(_ pages: [Page]) throws -> [SeparationCandidate] {
        try pages.map { try #require(PageSeparationService.candidate(for: $0, cut: .middle)) }
    }

    /// A model that says what the project looks like each time a page is read.
    private struct WatchingTranscriber: PageTranscribing {
        var modelName: String { "watching" }
        let whileReading: @MainActor @Sendable () async -> Void
        func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
            await whileReading()
            return "read by the model"
        }
    }

    private static var model: EngineChoice {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .appleIntelligence
        return EngineChoice(configuration: configuration)
    }

    @Test func theScansAreTakenAtOnceAndSeparatedBeforeAnyIsRead() async throws {
        let (document, scans) = try makeProject(scans: 3)
        defer { Fixtures.delete(document) }
        let untouched = Fixtures.sortedPages(of: document)[1]
        var looks: [(pages: Int, unread: Int)] = []
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in
            WatchingTranscriber { looks.append((document.unwrappedPages.count, document.pendingPages.count)) }
        })
        let separation = try #require(pipeline.startSeparating(try candidates(scans), in: document, engine: Self.model))

        // In this very turn, with nothing changed yet.
        let activity = try #require(pipeline.activity(for: document))
        #expect(activity.work == .separating && activity.phase == .separating && activity.totalCount == 6)
        #expect(pipeline.isImporting(document) && document.unwrappedPages.count == 6)
        for scan in scans {
            #expect(activity.holds(scan.persistentModelID) && scan.recognitionState == .recognized && !scan.plainText.isEmpty)
            #expect(ImportActivity.status(of: scan, in: activity) == .queued)
        }
        #expect(!activity.holds(untouched.persistentModelID) && ImportActivity.status(of: untouched, in: activity) == nil)
        // One at a time.
        #expect(pipeline.startSeparating(try candidates(scans), in: document) == nil)

        let result = await separation.value
        #expect(result == .init(scanCount: 3, separatedCount: 3))
        #expect(pipeline.activity(for: document) == nil && !pipeline.hasImportWork(document))

        // All nine pages were there when the first was read, and they were read one by one.
        #expect(looks.map(\.pages) == Array(repeating: 9, count: 6))
        #expect(looks.map(\.unread) == [6, 5, 4, 3, 2, 1])

        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.map(\.pageNumber) == Array(1...9) && document.totalPages == 9)
        #expect(pages.map(\.splitPosition) == [1, 2, 0, 1, 2, 0, 1, 2, 0])
        #expect(pages[2] === untouched && untouched.plainText == "text 2")
        #expect(pages.filter { $0.splitPosition != 0 }.allSatisfy { $0.plainText == "read by the model" && $0.recognitionState == .recognized && !$0.hasBeenEditedOrReviewed })
        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages.map(\.plainText) == pages.map(\.plainText))
        let kept = document.cachedStorageBytes
        document.recalculateStorageSize()
        #expect(kept == document.cachedStorageBytes)
    }

    @Test func whenItIsStoppedWhatWasDoneStays() async throws {
        let (document, scans) = try makeProject(scans: 2)
        defer { Fixtures.delete(document) }
        nonisolated(unsafe) weak var watched: ProjectImportPipeline?
        var reads = 0
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in
            WatchingTranscriber {
                reads += 1
                // In the middle of the second page.
                if reads == 2 { watched?.stopSeparating(in: document) }
            }
        })
        watched = pipeline
        let separation = try #require(pipeline.startSeparating(try candidates(scans), in: document, engine: Self.model))
        let result = await separation.value
        #expect(result.separatedCount == 2 && result.problem == nil)
        #expect(pipeline.activity(for: document) == nil)
        let halves = Fixtures.sortedPages(of: document).filter { $0.splitPosition != 0 }
        #expect(halves.map(\.recognitionState).first == .recognized)
        #expect(halves.dropFirst(2).allSatisfy { $0.recognitionState == .pending })
        // They can be read by hand, which nothing stands in the way of.
        #expect(ImportActivity.status(of: halves[3], in: pipeline.activity(for: document)) == .waiting)
        // What has been read is in the cache, and so are the others' texts.
        let cached = try #require(TextExportCacheService.loadCache(from: document)).pages
        #expect(Set(cached.map(\.pageNumber)) == Set(document.unwrappedPages.filter { $0.recognitionState != .pending }.map(\.pageNumber)))
    }

    /// The queue is busy with something else: nothing has been done to the scans, and nothing will be.
    @Test func whenItIsStoppedBeforeItsTurnNothingHasChanged() async throws {
        let (document, scans) = try makeProject(scans: 1)
        let (other, otherScans) = try makeProject(scans: 1)
        defer {
            Fixtures.delete(document)
            Fixtures.delete(other)
        }
        let (gate, open) = AsyncStream<Never>.makeStream()
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in WatchingTranscriber { for await _ in gate {} } })
        let first = try #require(pipeline.startSeparating(try candidates(otherScans), in: other, engine: Self.model))
        let second = try #require(pipeline.startSeparating(try candidates(scans), in: document, engine: Self.model))
        #expect(pipeline.activity(for: document)?.phase == .waiting)
        // What the Live Activity goes by.
        #expect(pipeline.runningActivity?.documentID == other.persistentModelID)
        #expect(pipeline.activity(for: document)?.holds(scans[0].persistentModelID) == true)

        pipeline.stopSeparating(in: document)
        #expect(await second.value == .init(scanCount: 1))
        #expect(pipeline.activity(for: document) == nil && !pipeline.hasImportWork(document))
        #expect(document.unwrappedPages.count == 2 && scans[0].plainText == "text 1" && scans[0].recognitionState == .recognized)
        open.finish()
        #expect(await first.value.separatedCount == 1)
    }

    /// Undoing a reading that ended after the scan was separated wrote the text of the whole scan to one half.
    @Test func nothingIsSeparatedWhilePagesAreReadAgain() async throws {
        let (document, scans) = try makeProject(scans: 1)
        defer { Fixtures.delete(document) }
        let pipeline = ProjectImportPipeline()
        let id = document.persistentModelID
        pipeline.pageOperationBegan(inProject: id)
        pipeline.pageOperationBegan(inProject: id)
        pipeline.pageOperationEnded(inProject: id)
        #expect(pipeline.isRunningPageOperation(in: document))
        #expect(pipeline.startSeparating(try candidates(scans), in: document) == nil && !pipeline.isImporting(document))
        pipeline.pageOperationEnded(inProject: id)
        #expect(!pipeline.isRunningPageOperation(in: document))
        #expect(try await Fixtures.separate(try candidates(scans), in: document, with: pipeline).separatedCount == 1)
    }

    /// While Apple Vision reads a page, the next ones are being looked at already (`readAhead`).
    @Test func aHalfThatIsTurnedWhileItWaitsIsReadTheNewWayUp() async throws {
        let (document, scans) = try makeProject(scans: 3)
        defer { Fixtures.delete(document) }
        let pipeline = ProjectImportPipeline()
        let separation = try #require(pipeline.startSeparating(try candidates(scans), in: document, engine: EngineChoice(configuration: .default)))
        let activity = try #require(pipeline.activity(for: document))
        while activity.completedCount == 0, pipeline.isImporting(document) { try await Task.sleep(for: .milliseconds(1)) }
        let turned = document.unwrappedPages.filter { $0.splitPosition != 0 && $0.visionLayoutData == nil }
        for page in turned { page.rotation = 180 }
        #expect(await separation.value.separatedCount == 3)
        #expect(turned.count >= 3)
        for page in turned { #expect(page.visionLayout?.recognizedAtRotation == 180) }
    }

    #if DEBUG && os(macOS)
    /// With no window to answer it in, the question kept the job and every import behind it waiting, and Stop did nothing.
    @Test(.timeLimit(.minutes(2)))
    func stoppingTakesTheQuestionForAnotherModelAlong() async throws {
        let (document, scans) = try makeProject(scans: 1)
        defer { Fixtures.delete(document) }
        var server = OCREngineConfiguration.default
        server.kind = .modelServer
        let pipeline = ProjectImportPipeline(isResponding: { _ in false })
        let separation = try #require(pipeline.startSeparating(try candidates(scans), in: document, engine: EngineChoice(configuration: server)))
        while pipeline.engineRequest == nil { try await Task.sleep(for: .milliseconds(20)) }
        pipeline.stopSeparating(in: document)
        let result = await separation.value
        #expect(result.separatedCount == 1 && result.problem == nil)
        #expect(pipeline.engineRequest == nil && !pipeline.hasImportWork(document))
        // The queue goes on.
        let (other, otherScans) = try makeProject(scans: 1)
        defer { Fixtures.delete(other) }
        #expect(try await Fixtures.separate(try candidates(otherScans), in: other, with: pipeline).separatedCount == 1)
    }
    #endif

    /// Page Numbering saves nothing while pages are processed, and may be off the screen, or closed, when that is over.
    @Test func numbersFoundMeanwhileAreSavedAfterwards() async throws {
        let texts = (7...18).map { "Some words that are on this page of the book, \($0) times over.\n\n\($0)" }
        let document = Fixtures.makeProject(texts: ["cover"] + texts, in: context)
        defer { Fixtures.delete(document) }
        let cover = Fixtures.sortedPages(of: document)[0]
        cover.imageData = Self.spread
        try context.save()

        let editor = PageNumberingEditor(document: document)
        let separation = try #require(ProjectImportPipeline.shared.startSeparating(try candidates([cover]), in: document, engine: EngineChoice(configuration: .default)))
        editor.draft.isEnabled = true
        editor.draft.usesDetection = true
        await editor.search?.value
        #expect(editor.draft.found != nil && !document.usesDetectedPageNumbers && editor.delayedSave != nil)

        #expect(await separation.value.separatedCount == 1)
        await editor.delayedSave?.value
        // They are looked for once more: the project has other pages now.
        await editor.search?.value
        #expect(document.usesDetectedPageNumbers && !editor.draft.hasUnsavedChanges)
        #expect(Fixtures.sortedPages(of: document).suffix(12).map(\.printedPageLabel) == (7...18).map(String.init))
    }

    @Test func aScanThatCannotBeReadKeepsItsTextAndTheOthersAreSeparated() async throws {
        let (document, scans) = try makeProject(scans: 2)
        defer { Fixtures.delete(document) }
        scans[0].imageData = Data([1, 2, 3])
        try context.save()
        let result = try await Fixtures.separate(try candidates(scans), in: document)
        #expect(result.separatedCount == 1)
        #expect(result.problem == PageSeparationError.imageUnavailable.localizedDescription)
        #expect(scans[0].splitPosition == 0 && scans[0].plainText == "text 1" && scans[0].recognitionState == .recognized)
        #expect(scans[1].splitPosition == 1 && scans[1].plainText.contains("LEFTSIDE"))
    }

    @Test func withoutRoomNothingIsSeparated() async throws {
        let (document, scans) = try makeProject(scans: 2)
        defer { Fixtures.delete(document) }
        let pipeline = ProjectImportPipeline(makeSureItCanBeSaved: { _, _, _, _ in throw PageSeparationError.notEnoughSpace })
        let result = try await Fixtures.separate(try candidates(scans), in: document, with: pipeline)
        #expect(result.separatedCount == 0 && result.problem == PageSeparationError.notEnoughSpace.localizedDescription)
        #expect(document.unwrappedPages.count == 4 && scans.allSatisfy { $0.plainText.hasPrefix("text") })
        #expect(document.unwrappedSharedScans.isEmpty)
    }

    /// As the page lists have it while an import looks for page numbers: a spinner in place of the number.
    @Test func aPageThatIsBeingSeparatedHasNoNumberYet() throws {
        let (document, scans) = try makeProject(scans: 1)
        defer { Fixtures.delete(document) }
        let pages = Fixtures.sortedPages(of: document)
        document.usesDetectedPageNumbers = true
        pages[1].printedNumber = "13"
        let pipeline = ProjectImportPipeline()
        let separation = pipeline.startSeparating(try candidates(scans), in: document, engine: EngineChoice(configuration: .default))
        let activity = try #require(pipeline.activity(for: document))
        let labels = document.pageLabels()
        #expect(ImportActivity.name(of: pages[0], otherwise: labels[1], in: activity) == nil)
        #expect(ImportActivity.name(of: pages[1], otherwise: labels[2], in: activity) == labels[2])
        separation?.cancel()
        pipeline.stopSeparating(in: document)
    }

    /// Deleting a project whose scans are being separated is like deleting one that is importing.
    @Test func theProjectCanBeDeletedMeanwhile() async throws {
        let (document, scans) = try makeProject(scans: 2)
        nonisolated(unsafe) weak var watched: ProjectImportPipeline?
        let context = context
        var reads = 0
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in
            WatchingTranscriber {
                reads += 1
                watched?.cancelImport(of: document)
                context.delete(document)
                try? context.save()
            }
        })
        watched = pipeline
        let separation = try #require(pipeline.startSeparating(try candidates(scans), in: document, engine: Self.model))
        #expect(await separation.value.problem == nil)
        #expect(reads == 1 && !document.isLive)
    }
}
