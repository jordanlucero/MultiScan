//
//  ImportProgressTests.swift
//  MultiScanTests
//
//  The import as the user sees it happen: a project whose pages exist before they are read, are read one at a time, and can be added to while it is open — plus the pieces around it (the activity views read, the journal that lets an import resume, the cache wrap-up).
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

/// End to end through the real pipeline and real Vision, in the hosted app's in-memory store. Serialized: the pipeline, its job queue, and the Smart Separate setting are process-wide.
@Suite("Importing page by page", .serialized)
struct IncrementalImportTests {
    private var pipeline: ProjectImportPipeline { .shared }
    private var context: ModelContext { AppModelContainer.shared.mainContext }

    /// Apple Vision, whatever the Debug OCR Engine setting on this Mac says.
    private var vision: EngineChoice { EngineChoice(configuration: .default) }

    private static func textScan(_ heading: String) -> Data {
        Fixtures.jpegData(Fixtures.scanImage(width: 850, height: 1100, columns: [(x: 0.1, width: 0.8, heading: heading)]))
    }

    private static func blankScan() -> Data {
        Fixtures.jpegData(Fixtures.scanImage(width: 850, height: 1100, columns: []))
    }

    private func project(named name: String) throws -> Document? {
        try context.fetch(FetchDescriptor<Document>()).first { $0.name == name }
    }

    /// Several pages are looked at together, and take different times. What comes of it goes in page by page all the same.
    @Test("Pages looked at together are read in order, each with its own text", .timeLimit(.minutes(5)))
    func pagesLookedAtTogetherStayApart() async throws {
        let headings = ["ANCHOR", "BRIDGE", "CASTLE", "DESERT", "EAGLE", "FOREST"]
        // The third has nothing on it, and is done long before the second.
        let images = headings.enumerated().map { index, heading in
            (data: index == 2 ? Self.blankScan() : Self.textScan(heading), fileName: "\(index + 1).jpg")
        }
        var begun: [UUID] = []
        var together = 0
        let pipeline = ProjectImportPipeline(notePageBeingRead: { page, ahead, _ in
            guard let page else { return }
            begun.append(page)
            together = max(together, ahead.count)
            #expect(!ahead.contains(page))
            #expect(Set(ahead).isDisjoint(with: begun), "a page that was read is not looked at again")
        })
        let uuid = try await pipeline.createProject(named: "Together \(UUID().uuidString.prefix(8))", images: images, engine: vision)
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer {
            context.delete(document)
            try? context.save()
        }

        let pages = Fixtures.sortedPages(of: document)
        #expect(begun == pages.compactMap(\.uuid))
        for (index, page) in pages.enumerated() {
            #expect(page.originalFileName == "\(index + 1).jpg")
            #expect(page.plainText.contains(headings[index]) == (index != 2), "page \(index + 1)")
            #expect(page.recognitionState == (index == 2 ? .empty : .recognized))
        }
        #if os(macOS)
        #expect(together == 2)
        #endif
    }

    @Test("Deleting a project that is still importing stops the import and leaves nothing behind")
    func deletingAnImportingProjectStopsItsImport() async throws {
        let name = "Deleted mid-import \(UUID().uuidString.prefix(8))"
        let images = (1...6).map { (data: Self.textScan("HEADING \($0)"), fileName: "\($0).jpg") }

        var deleted = false
        var pagesReadAfterDeletion = 0
        await #expect(throws: CancellationError.self) {
            _ = try await pipeline.createProject(named: name, images: images, engine: vision) { fraction in
                if deleted {
                    pagesReadAfterDeletion += 1
                    return
                }
                guard fraction > 0, let document = try? project(named: name) else { return }
                // What Home's Delete does once the first page has been read: stop the import, then delete, in one turn.
                #expect(pipeline.isImporting(document))
                pipeline.cancelImport(of: document)
                #expect(!pipeline.isImporting(document))
                context.delete(document)
                try? context.save()
                deleted = true
            }
        }

        #expect(deleted)
        // The five pages that were still waiting were never read, and the project did not come back.
        #expect(pagesReadAfterDeletion == 0)
        #expect(try project(named: name) == nil)

        // The queue is not left holding the stopped job: the next import runs.
        let nextName = "After a deleted import \(UUID().uuidString.prefix(8))"
        let uuid = try await pipeline.createProject(named: nextName, images: [(data: Self.textScan("NEXT HEADING"), fileName: "next.jpg")], engine: vision)
        let next = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer {
            context.delete(next)
            try? context.save()
        }
        #expect(next.unwrappedPages.first?.plainText.contains("NEXT") == true)
        #expect(!pipeline.isImporting(next))
    }

    @Test("Every page is in the project before any is read; each is read in turn; a blank page ends up 'empty'")
    func pagesExistBeforeTheyAreRead() async throws {
        let name = "Incremental \(UUID().uuidString.prefix(8))"
        let images = [
            (data: Self.textScan("FIRST HEADING"), fileName: "a.jpg"),
            (data: Self.blankScan(), fileName: "b.jpg"),
            (data: Self.textScan("THIRD HEADING"), fileName: "c.jpg"),
        ]

        // What the project looked like when the first page had just been read.
        var pageCountAtFirstProgress: Int?
        var pendingAtFirstProgress: Int?
        var totalAtFirstProgress: Int?
        var wasImportingAtFirstProgress = false

        let uuid = try await pipeline.createProject(named: name, images: images, engine: vision) { fraction in
            guard pageCountAtFirstProgress == nil, fraction > 0, let document = try? project(named: name) else { return }
            pageCountAtFirstProgress = document.unwrappedPages.count
            pendingAtFirstProgress = document.pendingPages.count
            totalAtFirstProgress = document.totalPages
            wasImportingAtFirstProgress = pipeline.isImporting(document)
        }
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer {
            context.delete(document)
            try? context.save()
        }

        // While it ran: all three pages were there, two still waiting, and the page count was already right.
        #expect(pageCountAtFirstProgress == 3)
        #expect(pendingAtFirstProgress == 2)
        #expect(totalAtFirstProgress == 3)
        #expect(wasImportingAtFirstProgress)

        // Afterwards: nothing is waiting, nothing is importing.
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.map(\.pageNumber) == [1, 2, 3])
        #expect(pages.map(\.originalFileName) == ["a.jpg", "b.jpg", "c.jpg"])
        #expect(pages.map(\.recognitionState) == [.recognized, .empty, .recognized])
        #expect(pages[0].plainText.contains("FIRST"))
        #expect(pages[1].plainText.isEmpty)
        #expect(pages[2].plainText.contains("THIRD"))
        #expect(pages.allSatisfy { $0.ocrEngine == "vision" })
        #expect(pages.allSatisfy { $0.thumbnailData != nil })
        #expect(pages.allSatisfy { $0.visionLayoutData != nil })
        // Being read by the import is not "edited since import".
        #expect(pages.allSatisfy { !$0.hasBeenEditedOrReviewed })
        #expect(!pipeline.isImporting(document))
        #expect(pipeline.activity(for: document) == nil)

        // The export cache was built once at the end and matches the pages.
        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages.map(\.pageNumber) == [1, 2, 3])
        #expect(cache.pages[0].plainText.contains("FIRST"))
    }

    @Test("While the engine is still being chosen, the project and its pages are already there")
    func theProjectIsPreparedWhileTheEngineIsChosen() async throws {
        let name = "Asking \(UUID().uuidString.prefix(8))"
        var pagesWhenAnswered: Int?
        var layoutsWhenAnswered = 0

        // Stands in for the alert: "the user" answers only once both pages are in the project and Apple Vision has read a layout.
        let engine = EngineChoice(asking: {
            for _ in 0..<500 {
                if let document = try? project(named: name),
                   document.unwrappedPages.count == 2,
                   document.unwrappedPages.contains(where: { $0.visionLayoutData != nil }) { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let document = try? project(named: name)
            pagesWhenAnswered = document?.unwrappedPages.count
            layoutsWhenAnswered = document?.unwrappedPages.filter { $0.visionLayoutData != nil }.count ?? 0
            #expect(document?.pendingPages.count == 2) // no text is written before the answer
            return .default
        })

        let uuid = try await pipeline.createProject(
            named: name,
            images: [(data: Self.textScan("ASKED FIRST"), fileName: "a.jpg"), (data: Self.textScan("ASKED SECOND"), fileName: "b.jpg")],
            engine: engine
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer {
            context.delete(document)
            try? context.save()
        }

        #expect(pagesWhenAnswered == 2)
        #expect(layoutsWhenAnswered >= 1)
        #expect(engine.resolved == .default)
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.allSatisfy { $0.recognitionState == .recognized && $0.ocrEngine == "vision" })
        #expect(pages[0].plainText.contains("FIRST") && pages[1].plainText.contains("SECOND"))
    }

    @Test("Pages added to a project go where they were asked for, and the pages already there keep their text")
    func addedPagesAreInsertedInPlace() async throws {
        let document = Fixtures.makeProject(named: "Adding \(UUID().uuidString.prefix(8))", texts: ["old one", "old two"], in: context)
        defer {
            context.delete(document)
            try? context.save()
        }
        let oldPages = Fixtures.sortedPages(of: document)

        try await pipeline.addPages(
            to: document,
            images: [
                (data: Self.textScan("NEWPAGE ALPHA"), fileName: "new-1.jpg"),
                (data: Self.textScan("NEWPAGE BETA"), fileName: "new-2.jpg"),
            ],
            insertAfter: 1,
            engine: vision
        )

        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.map(\.pageNumber) == [1, 2, 3, 4])
        #expect(pages.map(\.originalFileName) == ["page-1.jpg", "new-1.jpg", "new-2.jpg", "page-2.jpg"])
        #expect(pages[0] === oldPages[0])
        #expect(pages[3] === oldPages[1])
        #expect(pages[3].plainText == "old two")
        #expect(pages[1].plainText.contains("ALPHA"))
        #expect(pages[2].plainText.contains("BETA"))
        #expect(pages.allSatisfy { $0.recognitionState == .recognized })
        #expect(document.totalPages == 4)

        // The cache followed: old entries moved, new ones added, all of it fresh.
        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages.map(\.plainText)[0] == "old one")
        #expect(cache.pages.map(\.plainText)[3] == "old two")
        #expect(cache.pages[1].plainText.contains("ALPHA"))
    }

    @Test("Files picked for an open project are read when the addition's turn in the queue comes")
    func anAdditionsFilesAreReadInItsTurn() async throws {
        let document = Fixtures.makeProject(named: "Queued \(UUID().uuidString.prefix(8))", texts: ["old one"], in: context)
        defer {
            context.delete(document)
            try? context.save()
        }
        final class Seen { var atSecondRead: [String?] = []; var order: [String] = [] }
        let seen = Seen()
        let pipeline = self.pipeline
        let vision = self.vision

        // Two additions asked for one right after the other. Read up front, both sets of files were in hand (a PDF: rendered) before the first page of either was in the project.
        let first = Task {
            try await pipeline.addPages(to: document, engine: vision) {
                seen.order.append("first read")
                return [(data: Self.textScan("FIRSTADDED"), fileName: "first.jpg")]
            }
        }
        let second = Task {
            try await pipeline.addPages(to: document, engine: vision) {
                seen.order.append("second read")
                // The first addition is in the project, and read, by the time the second one's files are touched.
                seen.atSecondRead = Fixtures.sortedPages(of: document).filter { $0.recognitionState == .recognized }.map(\.originalFileName)
                return [(data: Self.textScan("SECONDADDED"), fileName: "second.jpg")]
            }
        }
        try await first.value
        try await second.value

        #expect(seen.order == ["first read", "second read"])
        #expect(seen.atSecondRead == ["page-1.jpg", "first.jpg"])
        #expect(Fixtures.sortedPages(of: document).map(\.originalFileName) == ["page-1.jpg", "first.jpg", "second.jpg"])

        // Nothing to add is not an error, and nothing is added.
        try await pipeline.addPages(to: document, engine: vision) { [] }
        #expect(document.totalPages == 3)
    }

    @Test("With Smart Separate on, a two-page scan becomes two pages that share one stored scan")
    func aSpreadIsSeparatedAsItIsRead() async throws {
        let settings = OCREngineSettings.shared
        let wasEnabled = settings.smartSeparateEnabled
        settings.smartSeparateEnabled = true
        defer { settings.smartSeparateEnabled = wasEnabled }

        let name = "Spread \(UUID().uuidString.prefix(8))"
        let uuid = try await pipeline.createProject(
            named: name,
            images: [
                (data: Fixtures.jpegData(Fixtures.spreadImage()), fileName: "spread.jpg"),
                (data: Self.textScan("AFTERWARD"), fileName: "single.jpg"),
            ],
            engine: vision
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer {
            context.delete(document)
            try? context.save()
        }

        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.count == 3)
        #expect(document.totalPages == 3)
        #expect(pages.map(\.splitPosition) == [1, 2, 0])
        #expect(pages[0].plainText.contains("LEFTSIDE"))
        #expect(!pages[0].plainText.contains("RIGHTSIDE"))
        #expect(pages[1].plainText.contains("RIGHTSIDE"))
        #expect(pages[2].plainText.contains("AFTERWARD"))

        // The storage figure, kept in small steps, is what counting everything comes to: images, thumbnails, layouts, text and the text cache.
        let figure = document.cachedStorageBytes
        document.recalculateStorageSize()
        #expect(figure == document.cachedStorageBytes)

        // One scan, stored once, shown by both pages; the single page keeps its own image.
        #expect(document.unwrappedSharedScans.count == 1)
        #expect(pages[0].sharedScan === pages[1].sharedScan)
        #expect(pages[0].imageData == nil && pages[1].imageData == nil)
        #expect(pages[0].imageCrop != nil && pages[1].imageCrop != nil)
        #expect(pages[2].sharedScan == nil && pages[2].imageData != nil)
        #expect(pages.allSatisfy { $0.recognitionState == .recognized })
        #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.count == 3)
    }

    @Test("The storage figure has the images from the moment the pages are in, not from the end of the import")
    func theStorageFigureSurvivesAnInterruption() async throws {
        let name = "Counted \(UUID().uuidString.prefix(8))"
        let images = (1...3).map { (data: Self.textScan("HEADING \($0)"), fileName: "\($0).jpg") }
        var figure: Int64?
        let uuid = try await pipeline.createProject(named: name, images: images, engine: vision) { fraction in
            // The app could quit here, with two pages to go.
            if figure == nil, fraction > 0 { figure = (try? project(named: name))?.cachedStorageBytes }
        }
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer {
            context.delete(document)
            try? context.save()
        }
        #expect(try #require(figure) > Int64(images.reduce(0) { $0 + $1.data.count }))

        // Added to, it stays exact.
        try await pipeline.addPages(to: document, images: Array(images.prefix(1)), insertAfter: 1, engine: vision)
        let kept = document.cachedStorageBytes
        document.recalculateStorageSize()
        #expect(kept == document.cachedStorageBytes)
    }

    @Test("Settings changed by a test don't reach the preferences of whoever runs it")
    func testsHaveSettingsOfTheirOwn() {
        let settings = OCREngineSettings.shared
        let wasEnabled = settings.smartSeparateEnabled
        defer { settings.smartSeparateEnabled = wasEnabled }
        let stored = UserDefaults.standard.object(forKey: "ocrSmartSeparateEnabled") as? Bool
        for value in [true, false] {
            settings.smartSeparateEnabled = value
            #expect(UserDefaults.standard.object(forKey: "ocrSmartSeparateEnabled") as? Bool == stored)
        }
    }

    @Test("Imported with “Don’t Recognize Text”, pages have no text — and what Apple Vision read is on them all the same")
    func pagesImportedWithoutTextKeepWhatVisionRead() async throws {
        var withoutText = OCREngineConfiguration.default
        withoutText.skipsText = true

        let uuid = try await pipeline.createProject(
            named: "No text \(UUID().uuidString.prefix(8))",
            images: [(data: Self.textScan("UNREAD FIRST"), fileName: "a.jpg"), (data: Self.textScan("UNREAD SECOND"), fileName: "b.jpg")],
            engine: EngineChoice(configuration: withoutText)
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer {
            context.delete(document)
            try? context.save()
        }

        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.count == 2)
        // Every page is in the project, read, and empty: "No Text", not "Not Recognized Yet".
        #expect(pages.allSatisfy { $0.recognitionState == .empty })
        #expect(pages.allSatisfy { $0.plainText.isEmpty })
        #expect(pages.allSatisfy { $0.ocrEngine == OCREngineKind.noTextProvenance })
        // Apple Vision ran as in any import.
        #expect(pages.allSatisfy { $0.visionLayoutData != nil })
        #expect(pages[0].visionTranscript?.contains("UNREAD FIRST") == true)
        #expect(pages[1].visionTranscript?.contains("UNREAD SECOND") == true)

        // So its text is one command away.
        #expect(PageRecognitionService.textCameFromModel(pages[0]))
        try await PageRecognitionService.restoreVisionText(pages[0])
        #expect(pages[0].plainText.contains("UNREAD FIRST"))
        #expect(pages[0].recognitionState == .recognized)
        #expect(pages[1].plainText.isEmpty)
    }

    @Test("Asked with Option held, the answer decides Smart Separate for the import — whatever Settings says", arguments: [true, false])
    func theAnswerDecidesSmartSeparateForTheImport(separates: Bool) async throws {
        let settings = OCREngineSettings.shared
        let wasEnabled = settings.smartSeparateEnabled
        settings.smartSeparateEnabled = !separates
        defer { settings.smartSeparateEnabled = wasEnabled }

        let name = "Asked about separating \(UUID().uuidString.prefix(8))"
        var layoutsWhenAnswered: Int?

        // Stands in for the sheet: answered once both scans are in the project, and a moment later — time in which an import that didn't wait would have read a layout.
        let engine = EngineChoice(decidesSmartSeparate: true, asking: {
            for _ in 0..<500 {
                if let document = try? project(named: name), document.unwrappedPages.count == 2 { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            try? await Task.sleep(for: .milliseconds(400))
            layoutsWhenAnswered = (try? project(named: name))?.unwrappedPages.filter { $0.visionLayoutData != nil }.count
            var answer = OCREngineConfiguration.default
            answer.smartSeparateEnabled = separates
            return answer
        })

        let uuid = try await pipeline.createProject(
            named: name,
            images: [
                (data: Fixtures.jpegData(Fixtures.spreadImage()), fileName: "spread.jpg"),
                (data: Self.textScan("AFTERWARD"), fileName: "single.jpg"),
            ],
            engine: engine
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer {
            context.delete(document)
            try? context.save()
        }

        // Separating is part of reading a layout: none was read before the answer.
        #expect(layoutsWhenAnswered == 0)
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.map(\.splitPosition) == (separates ? [1, 2, 0] : [0, 0]))
        #expect(document.unwrappedSharedScans.count == (separates ? 1 : 0))
        #expect(pages.allSatisfy { $0.recognitionState == .recognized })
    }
}

@Suite("Import activity")
struct ImportActivityTests {
    let container = Fixtures.container()

    @Test func aWaitingPageSaysWhetherItIsBeingReadQueuedOrLeftOver() throws {
        let context = container.mainContext
        let document = Document(name: "Activity", totalPages: 4)
        context.insert(document)
        let read = Page(pageNumber: 1, text: "done", imageData: nil)
        let waiting = (2...4).map { Page(pending: $0, imageData: nil, originalFileName: nil) }
        for page in [read] + waiting {
            page.document = document
            document.pages?.append(page)
        }
        try context.save()

        let activity = ImportActivity(
            documentID: document.persistentModelID,
            isNewProject: true,
            phase: .reading,
            queuedPageIDs: [waiting[0].persistentModelID, waiting[1].persistentModelID],
            currentPageID: waiting[0].persistentModelID,
            completedCount: 1,
            totalCount: 4
        )

        #expect(ImportActivity.status(of: read, in: activity) == nil)
        #expect(ImportActivity.status(of: waiting[0], in: activity) == .reading)
        #expect(ImportActivity.status(of: waiting[1], in: activity) == .queued)
        // Not in this import's queue: another device's page, or one an interrupted import left behind.
        #expect(ImportActivity.status(of: waiting[2], in: activity) == .waiting)
        #expect(ImportActivity.status(of: waiting[0], in: nil) == .waiting)
        #expect(activity.fraction == 0.25)
        #expect(document.pendingPages.count == 3)
    }

    @Test func importStatusCountsWhatIsImported() {
        #expect(ImportStatusView.headline(forReading: 3, of: 1200) == "Processing Page 3 of 1200…")
    }

    /// What VoiceOver says at the end of an import counts pages, which Smart Separate makes more of than there were scans.
    @Test func theEndOfAnImportCountsThePagesItMadeReady() {
        let count = ProjectImportPipeline.readyPageCount
        #expect(count(true, 200, 200, 0) == 200)
        // Picked up again with 12 pages to go: the project is ready, all of it.
        #expect(count(true, 200, 12, 0) == 200)
        // Added to a project that had 60.
        #expect(count(false, 100, 40, 1) == 40)
        // Nothing to call ready.
        #expect(count(true, 3, 3, 3) == nil)
        #expect(count(false, 60, 0, 0) == nil)
    }

    @Test func aPageWithoutTextSaysWhy() {
        typealias Cause = EmptyPageTextView.Cause
        #expect(Cause(provenance: OCREngineKind.noTextProvenance) == .notAskedFor)
        #expect(Cause(provenance: RecognitionProblem.imageUnavailable.failureProvenance) == .unreadable(reason: RecognitionProblem.imageUnavailable.text))
        // Read, by whatever engine, and nothing there.
        for provenance in ["vision", "appleintelligence", RecognitionProblem.emptyAnswer.fallbackProvenance, nil] {
            #expect(Cause(provenance: provenance) == .blank)
        }
    }

    @Test func theProgressOfTheQueueKeepsMovingAndNeverGoesBack() {
        var progress = ImportQueueProgress()
        var last = 0.0
        func step(finished: Int, of jobs: Int, reading: Double, done: Bool) {
            progress.update(finishedJobs: finished, jobs: jobs, reading: reading, somethingGotDone: done)
            #expect(progress.fraction >= last)
            last = progress.fraction
        }
        step(finished: 0, of: 1, reading: 0, done: false)
        #expect(last == 0)
        // An 800-page PDF is rendered: every page shows, and most of the bar is left for reading.
        for _ in 0..<800 {
            let before = last
            step(finished: 0, of: 1, reading: 0, done: true)
            #expect(last > before)
        }
        #expect(last < 0.5)
        step(finished: 0, of: 1, reading: 0.8, done: true)
        #expect(last == 0.8)
        // Another import joins the queue.
        step(finished: 0, of: 2, reading: 0.9, done: true)
        #expect(last < 1)
        step(finished: 1, of: 2, reading: 0.8, done: true)
        #expect(last == 0.9)
        step(finished: 1, of: 2, reading: 1, done: true)
        #expect(last == 1)
    }

    @Test func aPendingPageHasNoTextAndBecomesRecognizedWhenWrittenInto() {
        let page = Page(pending: 1, imageData: nil, originalFileName: "scan.jpg")
        #expect(page.recognitionState == .pending)
        #expect(page.attributedText.length == 0)
        #expect(page.plainText.isEmpty)

        // A page found empty leaves that state as soon as something is put on it — and only then.
        page.recognitionState = .empty
        page.attributedText = NSAttributedString(string: "")
        #expect(page.recognitionState == .empty)
        page.attributedText = NSAttributedString(string: "typed")
        #expect(page.recognitionState == .recognized)
        // Emptied by hand afterwards, it stays an (empty) editor.
        page.attributedText = NSAttributedString(string: "")
        #expect(page.recognitionState == .recognized)
    }

    @Test func anEngineChoiceAsksOnceAndRemembersTheAnswer() async {
        var server = OCREngineConfiguration.default
        server.kind = .modelServer
        server.serverModelID = "chosen-model"

        // Decided up front: nothing is asked.
        let decided = EngineChoice(configuration: server)
        #expect(decided.resolved == server)
        #expect(await decided.value() == server)

        var timesAsked = 0
        let asked = EngineChoice(asking: {
            timesAsked += 1
            return server
        })
        #expect(asked.resolved == nil)
        #expect(await asked.value() == server)
        #expect(await asked.value() == server)
        #expect(asked.resolved == server)
        #expect(timesAsked == 1)
    }

    @Test("The question is asked when the import is queued, not when its turn comes")
    func anEngineChoiceAsksAsSoonAsItIsMade() async throws {
        var asked: [String] = []
        var answers: [String: CheckedContinuation<OCREngineConfiguration, Never>] = [:]
        func choice(_ name: String) -> EngineChoice {
            EngineChoice(asking: {
                await withCheckedContinuation { continuation in
                    asked.append(name)
                    answers[name] = continuation
                }
            })
        }

        // Two additions queued one after the other. Nothing has started on either — no job has asked for a value — and both questions are already out.
        let first = choice("first")
        let second = choice("second")
        for _ in 0..<200 where asked.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(asked == ["first", "second"])
        #expect(first.resolved == nil && second.resolved == nil)

        // Answered before its import's turn has come, the answer is simply there when the job wants it.
        var server = OCREngineConfiguration.default
        server.kind = .modelServer
        try #require(answers["second"]).resume(returning: server)
        try #require(answers["first"]).resume(returning: .default)
        #expect(await second.value() == server)
        #expect(await first.value() == .default)
        #expect(second.resolved == server)
    }

    @Test func aModelThatIsntRespondingIsOfferedAgainAfterTheOthers() throws {
        var server = OCREngineConfiguration.default
        server.kind = .modelServer
        server.serverModelID = "gemma"
        var otherModel = server
        otherModel.serverModelID = "qwen"
        let vision = OCREngineOption(title: "Apple Vision", configuration: .default)
        // The server came back between the check and the listing: its model is still offered once, as Try Again, not twice.
        let listedAgain = OCREngineOption(title: "gemma", configuration: server)
        let other = OCREngineOption(title: "qwen", configuration: otherModel)

        let request = ProjectImportPipeline.replacementRequest(for: server, among: [vision, listedAgain, other], catalog: nil)
        #expect(request.options.map(\.title) == ["Apple Vision", "qwen"])
        #expect(request.unresponsive?.configuration == server)
        #expect(request.unresponsiveMessage(for: try #require(request.unresponsive)) == "gemma isn’t responding. Choose a model for this import:")
        // With nothing else on the server, Apple Vision is the one other model on offer.
        #expect(ProjectImportPipeline.replacementRequest(for: server, among: [vision], catalog: nil).options.map(\.title) == ["Apple Vision"])

        // The same model at another address is another model.
        var elsewhere = server
        elsewhere.serverBaseURL = URL(string: "http://192.168.1.20:1234")!
        #expect(!elsewhere.isSameModel(as: server))
        var otherOptions = server
        otherOptions.transformerTimeout = 999
        #expect(otherOptions.isSameModel(as: server))
    }

    @Test func aSecondAnswerReplacesTheChoiceForEveryProjectSharingIt() async {
        var server = OCREngineConfiguration.default
        server.kind = .modelServer
        let choice = EngineChoice(configuration: server)
        choice.replace(with: .default)
        #expect(choice.resolved == .default)
        #expect(await choice.value() == .default)
    }

    @Test func aSecondAnswerKeepsWhatWasSaidAboutSmartSeparate() async {
        var answer = OCREngineConfiguration.default
        answer.kind = .modelServer
        answer.smartSeparateEnabled = true
        let choice = EngineChoice(decidesSmartSeparate: true, asking: { answer })
        #expect(await choice.value().smartSeparateEnabled)

        // The server didn't respond and another model was chosen: the same import, still separating.
        choice.replace(with: .default)
        #expect(choice.resolved?.kind == .vision)
        #expect(choice.resolved?.smartSeparateEnabled == true)
        // An engine that was simply decided doesn't decide Smart Separate.
        #expect(!EngineChoice(configuration: .default).decidesSmartSeparate)
    }

    @Test func anImportWithoutTextIsNotAModelAndStaysWithoutTextWhenResumed() throws {
        var withoutText = OCREngineConfiguration.default
        withoutText.skipsText = true
        // Not Apple Vision as far as a remembered answer is concerned, and nothing a transformer is asked for.
        #expect(!withoutText.isSameModel(as: .default))
        #expect(!withoutText.usesTransformer)

        let defaults = Fixtures.defaults("ImportJournal-withoutText")
        let project = UUID()
        ImportJournal.set(ImportJournal.Entry(configuration: .default, smartSeparate: false, optimize: false, isNewProject: true, placeholderName: nil), for: project, in: defaults)
        #expect(ImportJournal.load(from: defaults)[project]?.skipsText == nil)

        // The answer arrives after the import began, as answers do.
        ImportJournal.updateEngine(withoutText, for: project, in: defaults)
        ImportJournal.updateSmartSeparate(true, for: project, in: defaults)
        let entry = try #require(ImportJournal.load(from: defaults)[project])
        #expect(entry.skipsText == true)
        #expect(entry.smartSeparate)

        // Resumed on a device whose setting is Quality: still without text.
        let settings = OCREngineSettings(defaults: Fixtures.defaults("ImportJournal-withoutText-settings"), appleIntelligenceAvailability: { true })
        let resumed = ImportJournal.configuration(for: entry, settings: settings)
        #expect(resumed.skipsText)
        #expect(resumed.kind == .vision)
        #expect(resumed.smartSeparateEnabled)

        // An entry from before the field existed is an ordinary import.
        let older = #"{"engineKind":"vision","serverBaseURL":"http://localhost:1234","serverModelID":"","smartSeparate":false,"optimize":false,"isNewProject":true}"#
        let decoded = try JSONDecoder().decode(ImportJournal.Entry.self, from: Data(older.utf8))
        #expect(!ImportJournal.configuration(for: decoded, settings: settings).skipsText)

        // And the option itself: last in the list, built on Apple Vision whatever the engine in Settings.
        let option = settings.withoutTextOption()
        #expect(option.configuration.skipsText && option.configuration.kind == .vision)
        #expect(settings.configuration(choosing: option).skipsText)
        #expect(!settings.configuration.skipsText)
    }

    @Test(.timeLimit(.minutes(1)))
    func onlyAnAbsentServerCountsAsNotResponding() async {
        // Nothing listens on port 1: refused at once.
        #expect(await !ModelServerAPI.isResponding(baseURL: URL(string: "http://127.0.0.1:1")!, timeout: 5))
        #expect(ModelServerAPI.isNotResponding(URLError(.cannotConnectToHost)))
        #expect(ModelServerAPI.isNotResponding(URLError(.cannotFindHost)))
        // A slow server, or a request that was stopped, is not the question's business.
        #expect(!ModelServerAPI.isNotResponding(URLError(.timedOut)))
        #expect(!ModelServerAPI.isNotResponding(URLError(.cancelled)))
    }

    @Test func theJournalRemembersHowAnImportWasBeingRead() {
        let defaults = Fixtures.defaults("ImportJournal")
        let first = UUID()
        let second = UUID()

        var server = OCREngineConfiguration.default
        server.kind = .modelServer
        server.serverModelID = "some-model"
        ImportJournal.set(ImportJournal.Entry(configuration: .default, smartSeparate: true, optimize: false, isNewProject: true, placeholderName: "Import today"), for: first, in: defaults)
        ImportJournal.set(ImportJournal.Entry(configuration: .default, smartSeparate: false, optimize: true, isNewProject: false, placeholderName: nil), for: second, in: defaults)
        ImportJournal.updateEngine(server, for: second, in: defaults)

        // A launch that picks the import up again counts itself; the count survives the engine being recorded.
        var resumed = ImportJournal.load(from: defaults)[first]!
        #expect(resumed.resumeCount == nil)
        resumed.resumeCount = 1
        ImportJournal.set(resumed, for: first, in: defaults)
        ImportJournal.updateEngine(.default, for: first, in: defaults)
        #expect(ImportJournal.load(from: defaults)[first]?.resumeCount == 1)

        let journal = ImportJournal.load(from: defaults)
        #expect(journal.count == 2)
        #expect(journal[first]?.engineKind == OCREngineKind.vision.rawValue)
        #expect(journal[first]?.smartSeparate == true)
        #expect(journal[first]?.placeholderName == "Import today")
        #expect(journal[second]?.engineKind == OCREngineKind.modelServer.rawValue)
        #expect(journal[second]?.serverModelID == "some-model")
        #expect(journal[second]?.isNewProject == false)

        ImportJournal.remove(first, from: defaults)
        ImportJournal.remove(second, from: defaults)
        #expect(ImportJournal.load(from: defaults).isEmpty)
    }
}

@Suite("Export cache during an import")
struct ExportCacheReconcileTests {
    let container = Fixtures.container()

    @Test func shiftingMakesRoomWithoutAddingEntries() throws {
        let document = Fixtures.makeProject(texts: ["one", "two", "three"], in: container.mainContext)

        TextExportCacheService.shiftEntries(from: 2, by: 2, in: document)

        let cache = try #require(TextExportCacheService.loadCache(from: document))
        #expect(cache.pages.map(\.pageNumber) == [1, 4, 5])
        #expect(cache.pages.map(\.plainText) == ["one", "two", "three"])
    }

    @Test func reconcileKeepsWhatMatchesFillsInWhatIsKnownAndLeavesOutPagesStillWaiting() throws {
        let context = container.mainContext
        let document = Fixtures.makeProject(texts: ["one", "two"], in: context)
        let existing = try #require(TextExportCacheService.loadCache(from: document))

        // An import adds two pages at the end: one read, one still waiting.
        let added = Page(pageNumber: 3, text: "three", imageData: nil, originalFileName: "page-3.jpg")
        let waiting = Page(pending: 4, imageData: nil, originalFileName: "page-4.jpg")
        for page in [added, waiting] {
            page.document = document
            document.pages?.append(page)
        }
        try context.save()

        let known = [added.persistentModelID: PageCacheEntry(from: added)]
        TextExportCacheService.reconcile(document, known: known)

        var cache = try #require(TextExportCacheService.loadCache(from: document))
        #expect(cache.pages.map(\.pageNumber) == [1, 2, 3])
        #expect(cache.pages.map(\.plainText) == ["one", "two", "three"])
        // Untouched entries are the same bytes as before.
        #expect(cache.pages[0].rtfData == existing.pages[0].rtfData)
        // A page is still waiting, so the cache is not mistaken for complete.
        #expect(TextExportCacheService.loadFreshCache(from: document) == nil)

        // Once the last page has been read, the same call completes it — and an entry that no longer matches its page (edited meanwhile) is rebuilt from the page.
        waiting.attributedText = NSAttributedString(string: "four", attributes: [.font: PageTextStyle.storageFont])
        waiting.recognitionState = .recognized
        Fixtures.sortedPages(of: document)[0].attributedText = NSAttributedString(string: "one, edited", attributes: [.font: PageTextStyle.storageFont])
        TextExportCacheService.reconcile(document)

        cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages.map(\.plainText) == ["one, edited", "two", "three", "four"])
    }
}
