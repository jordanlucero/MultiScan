//
//  ImportRecoveryTests.swift
//  MultiScanTests
//
//  What an import does when something goes wrong around it: the disk fills up, the project is taken away or changed while the import waits, the app ends in the middle of a page.
//

import CoreGraphics
import Foundation
import ImageIO
import SwiftData
import Testing
@testable import MultiScan

/// Each test has a pipeline of its own, so that one that can't save doesn't stop the imports of other tests. The store is the hosted app's, in memory.
@Suite("Imports that run into trouble", .serialized)
struct ImportRecoveryTests {
    private var context: ModelContext { AppModelContainer.shared.mainContext }
    private var vision: EngineChoice { EngineChoice(configuration: .default) }

    /// Whether saving works at the moment.
    private final class Disk {
        var isFull = false
        var failedSaves = 0

        func save(_ context: ModelContext) throws {
            guard !isFull else {
                failedSaves += 1
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try context.save()
        }
    }

    private static func textScan(_ heading: String) -> Data {
        Fixtures.jpegData(Fixtures.scanImage(width: 850, height: 1100, columns: [(x: 0.1, width: 0.8, heading: heading)]))
    }

    private static func smallScans(_ count: Int) -> [(data: Data, fileName: String)] {
        let data = Fixtures.jpegData(Fixtures.scanImage(width: 120, height: 160, columns: []))
        return (1...count).map { (data, "new-\($0).jpg") }
    }

    private func remove(_ documents: Document...) {
        for document in documents where document.isLive { context.delete(document) }
        try? context.save()
    }

    // MARK: Inserting pages

    /// The project as it was before pages were added to it, in the interface and in the store.
    private func expectUntouched(_ document: Document, texts: [String], storageBytes: Int64) throws {
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.map(\.pageNumber) == Array(1...texts.count))
        #expect(pages.map(\.plainText) == texts)
        #expect(document.totalPages == texts.count)
        #expect(document.cachedStorageBytes == storageBytes)
        // The text cache moved back along with them.
        let cached = try #require(TextExportCacheService.loadCache(from: document)).pages.sorted { $0.pageNumber < $1.pageNumber }
        #expect(cached.map(\.pageNumber) == Array(1...texts.count))
        #expect(cached.map(\.plainText) == texts)

        let id = document.persistentModelID
        let stored = try #require(try ModelContext(AppModelContainer.shared).fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.persistentModelID == id })).first)
        #expect(stored.sortedPages.map(\.plainText) == texts)
        #expect(stored.sortedPages.map(\.pageNumber) == Array(1...texts.count))
    }

    /// The scans go in 16 at a time, and 128 at a time where pages have to move for them.
    @Test("An addition that can't be saved to the end leaves the project as it was", .timeLimit(.minutes(2)), arguments: [(1, 140), (3, 20)])
    func aFailedInsertionLeavesTheProjectAsItWas(insertAfter: Int, scans: Int) async throws {
        let texts = ["one", "two", "three"]
        let document = Fixtures.makeProject(named: "Disk full \(UUID().uuidString.prefix(8))", texts: texts, in: context)
        defer { remove(document) }
        let storageBytes = document.cachedStorageBytes

        let disk = Disk()
        var mostPages = 0
        let pipeline = ProjectImportPipeline(save: { context in
            // The first batch goes in; there is no room for the second.
            let count = document.unwrappedPages.count
            disk.isFull = count == texts.count + scans
            if !disk.isFull { mostPages = max(mostPages, count) }
            try disk.save(context)
        })
        do {
            try await pipeline.addPages(to: document, images: Self.smallScans(scans), insertAfter: insertAfter, engine: vision)
            Issue.record("The addition ended as if everything had gone in")
        } catch ProjectImportPipeline.ImportError.notAdded(let reason) {
            #expect(reason == CocoaError(.fileWriteOutOfSpace).localizedDescription)
        }

        #expect(disk.failedSaves == 1)
        #expect(mostPages > texts.count)
        try expectUntouched(document, texts: texts, storageBytes: storageBytes)
        #expect(!pipeline.hasImportWork(document))
    }

    @Test("An addition that is stopped halfway leaves the project as it was", .timeLimit(.minutes(2)))
    func aStoppedInsertionLeavesTheProjectAsItWas() async throws {
        let texts = ["one", "two"]
        let document = Fixtures.makeProject(named: "Stopped \(UUID().uuidString.prefix(8))", texts: texts, in: context)
        defer { remove(document) }
        let storageBytes = document.cachedStorageBytes

        let pipeline = ProjectImportPipeline()
        let addition = Task { try await pipeline.addPages(to: document, images: Self.smallScans(140), insertAfter: 1, engine: vision) }
        while document.unwrappedPages.count == 2 { await Task.yield() }
        addition.cancel()
        await #expect(throws: CancellationError.self) { try await addition.value }

        try expectUntouched(document, texts: texts, storageBytes: storageBytes)
    }

    @Test("After an addition ran out of room, the same files can be added again, and a page read by hand meanwhile stays", .timeLimit(.minutes(2)))
    func anAdditionCanBeRepeated() async throws {
        let document = Fixtures.makeProject(named: "Repeated \(UUID().uuidString.prefix(8))", texts: ["one", "two"], in: context)
        defer { remove(document) }

        var checks = 0
        let full = ProjectImportPipeline(makeSureItCanBeSaved: { document, _, _, _ in
            checks += 1
            guard checks == 2 else { return }
            let page = Fixtures.sortedPages(of: document)[9]
            page.plainText = "typed by hand"
            page.recognitionState = .recognized
            throw PageSeparationError.notEnoughSpace
        })
        // It can't be said that none of them went in.
        await #expect(throws: PageSeparationError.notEnoughSpace) {
            try await full.addPages(to: document, images: Self.smallScans(140), insertAfter: 1, engine: vision)
        }
        #expect(Fixtures.sortedPages(of: document).map(\.plainText) == ["one", "typed by hand", "two"])
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == [1, 2, 3])
        #expect(document.totalPages == 3)

        try await ProjectImportPipeline().addPages(to: document, images: Self.smallScans(3), insertAfter: 2, engine: vision)
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.map(\.originalFileName) == ["page-1.jpg", "new-9.jpg", "new-1.jpg", "new-2.jpg", "new-3.jpg", "page-2.jpg"])
        #expect(pages.map(\.pageNumber) == Array(1...6))
        #expect(document.pendingPages.isEmpty)
    }

    /// Each time writes every later page and the text cache of the whole project, which in a long project holds the interface up for a second.
    @Test("The pages behind an insertion aren't moved for every handful of scans", .timeLimit(.minutes(2)))
    func laterPagesMoveOnce() async throws {
        let document = Fixtures.makeProject(named: "Moved once \(UUID().uuidString.prefix(8))", texts: ["one", "two"], in: context)
        defer { remove(document) }
        let last = try #require(Fixtures.sortedPages(of: document).last)

        var places: [Int] = []
        let pipeline = ProjectImportPipeline(save: { context in
            if places.last != last.pageNumber { places.append(last.pageNumber) }
            try context.save()
        })
        try await pipeline.addPages(to: document, images: Self.smallScans(40), insertAfter: 1, engine: vision)
        #expect(places == [42])
    }

    // MARK: Saving what was read

    @Test("An import whose text can't be saved says so, and keeps the project")
    func anImportThatCannotBeSavedIsNotComplete() async throws {
        let name = "Not saved \(UUID().uuidString.prefix(8))"
        let disk = Disk()
        let pipeline = ProjectImportPipeline(save: disk.save)

        do {
            try await pipeline.createProject(
                named: name,
                images: [(data: Self.textScan("FIRST"), fileName: "a.jpg"), (data: Self.textScan("SECOND"), fileName: "b.jpg")],
                engine: vision
            ) { _ in disk.isFull = true }
            Issue.record("The import ended as if everything had been saved")
        } catch ProjectImportPipeline.ImportError.notSaved(let project, _) {
            #expect(project == name)
        }

        // What was read is still in the context, for the next save that works.
        let document = try #require(try context.fetch(FetchDescriptor<Document>()).first { $0.name == name })
        defer { remove(document) }
        #expect(Fixtures.sortedPages(of: document).map(\.recognitionState) == [.recognized, .recognized])
        #expect(!pipeline.isImporting(document))
    }

    @Test("Pages added to a project that is still arriving leave room for the ones on their way")
    func anAdditionToAnArrivingProjectLeavesItsGaps() async throws {
        let document = Fixtures.makeProject(named: "Arriving \(UUID().uuidString.prefix(8))", texts: ["1", "2", "3", "40", "41"], in: context)
        defer { remove(document) }
        let pages = Fixtures.sortedPages(of: document)
        pages[3].pageNumber = 40
        pages[4].pageNumber = 41
        document.totalPages = 300
        try context.save()
        let pipeline = ProjectImportPipeline(isSyncing: { true })
        var separating = OCREngineConfiguration.default
        separating.smartSeparateEnabled = true

        // Asked for behind page 2, and separated on the way.
        try await pipeline.addPages(
            to: document,
            images: [(data: Fixtures.jpegData(Fixtures.spreadImage()), fileName: "spread.jpg")],
            insertAfter: 2,
            engine: EngineChoice(decidesSmartSeparate: true) { separating }
        )
        #expect(Fixtures.sortedPages(of: document).map(\.pageNumber) == [1, 2, 3, 40, 41, 301, 302])
        #expect(pages.map(\.pageNumber) == [1, 2, 3, 40, 41])
        // It still says that pages are missing.
        #expect(document.totalPages == 302)

        // The user knows, and wants it behind page 2 all the same.
        try await pipeline.addPages(to: document, insertion: PageInsertion(.after, pages[1]), evenIfIncomplete: true, engine: vision) { Self.smallScans(1) }
        #expect(pages.map(\.pageNumber) == [1, 2, 4, 41, 42])
        #expect(document.totalPages == 303)

        // In a store that was never in iCloud nothing is on its way.
        try await ProjectImportPipeline(isSyncing: { false }).addPages(to: document, images: Self.smallScans(1), engine: vision)
        #expect(document.totalPages == document.unwrappedPages.count)
    }

    @Test("A shortcut can say why an import couldn't be saved")
    func shortcutsGetTheReason() {
        // Shortcuts shows an error's own words only when it conforms to this.
        for error: any Error in [PageSeparationError.notEnoughSpace, PageSeparationError.notSaved("Reason."), ProjectImportPipeline.ImportError.notAdded(reason: "Reason.")] {
            let told = (error as? any CustomLocalizedStringResourceConvertible).map { String(localized: $0.localizedStringResource) }
            #expect(told == error.localizedDescription)
        }
    }

    @Test("A page that is separated while an addition waits stays together")
    func aPageSeparatedWhileAnAdditionWaitsStaysTogether() async throws {
        let document = Fixtures.makeProject(named: "Separated meanwhile \(UUID().uuidString.prefix(8))", texts: ["first half", "next"], in: context)
        defer { remove(document) }
        let pages = Fixtures.sortedPages(of: document)
        let context = self.context

        try await ProjectImportPipeline().addPages(to: document, insertion: PageInsertion(.after, pages[0]), engine: vision) {
            // The files of an addition are read when its turn comes. This is what the import ahead of it has done by then.
            pages[1].pageNumber = 3
            let second = Page(pageNumber: 2, text: "second half", imageData: nil)
            second.document = document
            document.pages?.append(second)
            let scan = SharedScan(imageData: Data([1]), originalFileName: nil, document: document)
            context.insert(scan)
            for (index, half) in [pages[0], second].enumerated() {
                half.sharedScan = scan
                half.splitPosition = index + 1
            }
            try context.save()
            return Self.smallScans(1)
        }

        let sorted = Fixtures.sortedPages(of: document)
        #expect(sorted.map(\.pageNumber) == [1, 2, 3, 4])
        #expect(sorted.map { $0.originalFileName == "new-1.jpg" } == [false, false, true, false])
        #expect(sorted.last === pages[1])
    }

    @Test("A save that fails just as a scan is separated costs neither page its text")
    func aFailedSaveDuringSeparationIsMadeUpFor() async throws {
        let name = "Separated on a full disk \(UUID().uuidString.prefix(8))"
        let disk = Disk()
        let pipeline = ProjectImportPipeline(save: { context in
            let project = try? context.fetch(FetchDescriptor<Document>()).first { $0.name == name }
            disk.isFull = disk.failedSaves == 0 && project?.unwrappedPages.contains { $0.splitPosition == 2 } == true
            try disk.save(context)
        })
        var separating = OCREngineConfiguration.default
        separating.smartSeparateEnabled = true

        var fractions: [Double] = []
        let uuid = try await pipeline.createProject(
            named: name,
            images: [(data: Fixtures.jpegData(Fixtures.spreadImage()), fileName: "spread.jpg")],
            engine: EngineChoice(decidesSmartSeparate: true) { separating }
        ) { fractions.append($0) }
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        #expect(disk.failedSaves == 1)
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.map(\.splitPosition) == [1, 2])
        #expect(pages.map(\.recognitionState) == [.recognized, .recognized])
        #expect(pages.first?.plainText.contains("LEFTSIDE") == true)
        #expect(pages.last?.plainText.contains("RIGHTSIDE") == true)
        #expect(fractions == [0.5, 1])
    }

    @Test("A two-page scan stays one page, with its text, when the store won't take another")
    func aSpreadThatCannotBeSeparatedKeepsItsText() async throws {
        let name = "No room to separate \(UUID().uuidString.prefix(8))"
        // There was room for the pages; it is gone when they are read.
        var checks = 0
        let pipeline = ProjectImportPipeline(makeSureItCanBeSaved: { _, _, _, _ in
            checks += 1
            if checks > 1 { throw PageSeparationError.notEnoughSpace }
        })
        var separating = OCREngineConfiguration.default
        separating.smartSeparateEnabled = true

        // Nothing but spreads: counted as failures, they would take the whole project with them.
        let spread = Fixtures.jpegData(Fixtures.spreadImage())
        let uuid = try await pipeline.createProject(
            named: name,
            images: [(data: spread, fileName: "a.jpg"), (data: spread, fileName: "b.jpg")],
            engine: EngineChoice(decidesSmartSeparate: true) { separating }
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        #expect(checks == 3)
        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.map(\.splitPosition) == [0, 0])
        #expect(pages.map(\.recognitionState) == [.recognized, .recognized])
        for page in pages {
            #expect(page.plainText.contains("LEFTSIDE"))
            #expect(page.plainText.contains("RIGHTSIDE"))
            #expect(page.imageData != nil)
            #expect(page.visionLayoutData != nil)
        }
        #expect(document.unwrappedSharedScans.isEmpty)
        // Said once, and not as pages that couldn't be processed.
        #expect(pipeline.notices.map(\.message) == [ProjectImportPipeline.unseparatedNotice(scans: 2, projectName: name).message])
    }

    // MARK: While it waits

    @Test("A page that was turned, and had an illustration captured, while it waited keeps both when it is separated", .timeLimit(.minutes(2)))
    func separatingAWaitingPageDividesWhatIsOnIt() async throws {
        let name = "Turned \(UUID().uuidString.prefix(8))"
        let context = self.context
        // Turned upside down, the right-hand page of the scan is on the left.
        let onTheRight = CGRect(x: 0.1, y: 0.3, width: 0.1, height: 0.2)
        let onTheLeft = CGRect(x: 0.8, y: 0.3, width: 0.1, height: 0.2)

        // The layouts of this import wait for the answer, so the page is still untouched here.
        let engine = EngineChoice(decidesSmartSeparate: true) {
            var page: Page?
            while page == nil {
                page = try? context.fetch(FetchDescriptor<Document>()).first { $0.name == name }?.unwrappedPages.first
                await Task.yield()
            }
            if let page {
                page.rotation = 180
                page.increaseContrast = true
                for rect in [onTheRight, onTheLeft] {
                    let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: rect, pixelSize: CGSize(width: 40, height: 20), isDraft: false)
                    context.insert(capture)
                    page.captures?.append(capture)
                }
            }
            var separating = OCREngineConfiguration.default
            separating.smartSeparateEnabled = true
            return separating
        }
        let uuid = try await ProjectImportPipeline().createProject(
            named: name,
            images: [(data: Fixtures.jpegData(Fixtures.spreadImage()), fileName: "spread.jpg")],
            engine: engine
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        let pages = Fixtures.sortedPages(of: document)
        #expect(pages.map(\.splitPosition) == [1, 2])
        #expect(pages.map(\.rotation) == [180, 180])
        #expect(pages.map(\.increaseContrast) == [true, true])
        #expect(pages.map { $0.unwrappedCaptures.count } == [1, 1])

        // Each is measured on its own half now, and is the same place on the scan as before.
        for (page, original) in zip(pages, [onTheLeft, onTheRight]) {
            let capture = try #require(page.unwrappedCaptures.first)
            let half = NormalizedGeometry.rotated(try #require(page.imageCrop), clockwise: 180)
            let place = NormalizedGeometry.absolute(capture.normalizedRect, in: half)
            #expect(abs(place.minX - original.minX) < 0.01)
            #expect(abs(place.width - original.width) < 0.01)
            // And the page's text refers to it.
            #expect(InlineAttachments.captureIDs(in: page.attributedText) == [capture.uuid])
        }
    }

    @Test("A project with an addition in the queue can't be combined away", .timeLimit(.minutes(2)))
    func waitingAdditionsKeepAProjectFromBeingCombined() async throws {
        // `ProjectCombiner` asks the app's own pipeline.
        let pipeline = ProjectImportPipeline.shared
        let first = Fixtures.makeProject(named: "Combining A", texts: ["a"], in: context)
        let second = Fixtures.makeProject(named: "Combining B", texts: ["b"], in: context)
        let third = Fixtures.makeProject(named: "Combining C", texts: ["c"], in: context)
        defer { remove(first, second, third) }
        let vision = self.vision
        #expect(ProjectCombiner.obstacle(to: [second, third]) == nil)

        var whileWaiting: ProjectCombiner.Obstacle?
        var whileReadingFiles: ProjectCombiner.Obstacle?
        let running = Task {
            try await pipeline.addPages(to: first, engine: vision) {
                // The addition to the second project is behind this one.
                while !pipeline.hasImportWork(second) { await Task.yield() }
                whileWaiting = ProjectCombiner.obstacle(to: [second, third])
                return []
            }
        }
        let queued = Task {
            try await pipeline.addPages(to: second, engine: vision) {
                whileReadingFiles = ProjectCombiner.obstacle(to: [second, third])
                return []
            }
        }
        _ = try await running.value
        _ = try await queued.value

        #expect(whileWaiting == .importing)
        #expect(whileReadingFiles == .importing)
        #expect(ProjectCombiner.obstacle(to: [second, third]) == nil)
    }

    @Test("Deleting a project stops an addition that is still reading its files")
    func deletingStopsTheReadingOfFiles() async throws {
        let document = Fixtures.makeProject(named: "Deleted early", texts: ["a"], in: context)
        let context = self.context
        let pipeline = ProjectImportPipeline()
        var wasStopped = false

        await #expect(throws: CancellationError.self) {
            try await pipeline.addPages(to: document, engine: vision) {
                pipeline.cancelImport(of: document)
                context.delete(document)
                try? context.save()
                wasStopped = Task.isCancelled
                return Self.smallScans(1)
            }
        }
        #expect(wasStopped)
    }

    /// Stands in for a model: says what `answer` says.
    private nonisolated struct FakeModel: PageTranscribing {
        let modelName = "fake"
        let answer: @MainActor @Sendable () async -> String

        func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
            await answer()
        }
    }

    private var modelServer: EngineChoice {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .modelServer
        configuration.serverModelID = "fake"
        configuration.smartSeparateEnabled = true
        return EngineChoice(decidesSmartSeparate: true) { configuration }
    }

    @Test("A page that was read by hand and corrected while the model was reading it keeps the corrections")
    func theModelsAnswerDoesNotReplaceCorrections() async throws {
        let name = "Corrected \(UUID().uuidString.prefix(8))"
        let context = self.context
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in
            FakeModel {
                let page = try? context.fetch(FetchDescriptor<Document>()).first { $0.name == name }?.unwrappedPages.first
                page?.plainText = "corrected by hand"
                page?.recognitionState = .recognized
                return "FIRST the quick brown fox, as the model reads it"
            }
        })
        let uuid = try await pipeline.createProject(named: name, images: [(data: Self.textScan("FIRST"), fileName: "a.jpg")], engine: modelServer)
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        let page = try #require(document.unwrappedPages.first)
        #expect(page.plainText == "corrected by hand")
        #expect(page.ocrEngine?.contains("fake") != true)
    }

    @Test("An import says once how many pages its model couldn't read, and leaves blank ones out of the count")
    func pagesReadByAppleVisionInsteadAreReported() async throws {
        let name = "Fallback \(UUID().uuidString.prefix(8))"
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in FakeModel { "" } })
        let uuid = try await pipeline.createProject(
            named: name,
            images: [(data: Self.textScan("FIRST"), fileName: "a.jpg"), (data: Self.textScan("SECOND"), fileName: "b.jpg")] + Self.smallScans(1),
            engine: modelServer
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        #expect(Fixtures.sortedPages(of: document).map(\.recognitionState) == [.recognized, .recognized, .empty])
        #expect(pipeline.notices.count == 1)
        let expected = ProjectImportPipeline.fallbackNotice(for: [.emptyAnswer, .emptyAnswer], projectName: name)
        #expect(pipeline.notices.first?.message == expected?.message)
        #expect(ProjectImportPipeline.fallbackNotice(for: [], projectName: name) == nil)
    }

    // MARK: While the app isn't in front

    @Test("A page the model couldn't read while the app was in the background is read again", .timeLimit(.minutes(2)))
    func aPageSpoiledInTheBackgroundIsReadAgain() async throws {
        // The app leaves the front while the model is at the first page, and the model fails there. It is back when the import has waited.
        var isInFront = true
        var departures = 0
        var waits = 0
        var models = 0
        let presence = AppPresence(departures: { departures }, isInFront: { isInFront }, waitForReturn: {
            waits += 1
            isInFront = true
        })
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in
            models += 1
            return BackgroundedModel(isWorking: {
                if departures == 0 {
                    departures += 1
                    isInFront = false
                }
                return isInFront
            })
        }, presence: presence)
        let uuid = try await pipeline.createProject(
            named: "Backgrounded \(UUID().uuidString.prefix(8))",
            images: [(data: Self.textScan("FIRST"), fileName: "a.jpg"), (data: Self.textScan("SECOND"), fileName: "b.jpg")],
            engine: modelServer
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        #expect(waits == 1)
        // A new model, one that doesn't remember the failure.
        #expect(models == 2)
        #expect(Fixtures.sortedPages(of: document).map(\.ocrEngine) == ["server:backgrounded", "server:backgrounded"])
        #expect(pipeline.notices.isEmpty)
    }

    @Test("A page that waits for the app to come back isn't noted as the page being read", .timeLimit(.minutes(2)))
    func aPageThatIsHeldIsNotNotedAsBeingRead() async throws {
        // What the next launch would find in the journal, had the app ended at that moment.
        var noted: UUID?
        var notedWhileReading: [UUID?] = []
        var notedWhileWaiting: [UUID?] = []
        var isInFront = false
        let presence = AppPresence(isInFront: { isInFront }, waitForReturn: {
            notedWhileWaiting.append(noted)
            isInFront = true
        })
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in
            BackgroundedModel(isWorking: {
                notedWhileReading.append(noted)
                return isInFront
            })
        }, presence: presence, notePageBeingRead: { page, _, _ in noted = page })
        let uuid = try await pipeline.createProject(
            named: "Held \(UUID().uuidString.prefix(8))",
            images: [(data: Self.textScan("FIRST"), fileName: "a.jpg")],
            engine: modelServer
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        let page = try #require(document.unwrappedPages.first?.uuid)
        #expect(notedWhileWaiting == [nil])
        // Named again for the second attempt: a page that does end the app is still noticed.
        #expect(notedWhileReading == [page, page])
    }

    @Test("A model that fails in front, or for a shortcut, isn't waited for", .timeLimit(.minutes(2)), arguments: [true, false])
    func aFailureThatCountsIsTakenAsItIs(isInFront: Bool) async throws {
        var waits = 0
        let presence = AppPresence(isInFront: { isInFront }, waitForReturn: { waits += 1 })
        let pipeline = ProjectImportPipeline(makeTranscriber: { _ in BackgroundedModel(isWorking: { false }) }, presence: presence)
        var configuration = OCREngineConfiguration.default
        configuration.kind = .modelServer
        let uuid = try await pipeline.createProject(
            named: "Failing \(UUID().uuidString.prefix(8))",
            images: [(data: Self.textScan("FIRST"), fileName: "a.jpg")],
            engine: EngineChoice(configuration: configuration, isAttended: isInFront)
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        #expect(waits == 0)
        #expect(document.unwrappedPages.first?.ocrEngine == RecognitionProblem.modelUnavailable.fallbackProvenance)
    }

    /// Reads a page when `isWorking`, and otherwise fails like a server that has gone.
    private nonisolated struct BackgroundedModel: PageTranscribing {
        let modelName = "backgrounded"
        let isWorking: @MainActor @Sendable () -> Bool

        func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
            guard await isWorking() else { throw ModelTranscriptionError.serverUnreachable(address: "") }
            return "as the model reads it"
        }
    }

    // MARK: When nobody is there

    @Test("A shortcut whose model server isn't running gets Apple Vision's text, and asks nothing", .timeLimit(.minutes(2)))
    func anUnattendedImportDoesNotAsk() async throws {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .modelServer
        let pipeline = ProjectImportPipeline(isResponding: { _ in false }, makeTranscriber: { _ in BackgroundedModel(isWorking: { false }) })
        let uuid = try await pipeline.createProject(
            named: "Unattended \(UUID().uuidString.prefix(8))",
            images: [(data: Self.textScan("FIRST"), fileName: "a.jpg")],
            engine: EngineChoice(configuration: configuration, isAttended: false)
        )
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        #expect(pipeline.engineRequest == nil)
        #expect(document.unwrappedPages.first?.plainText.contains("FIRST") == true)
    }

    @Test("An import stopped while it waits for its turn ends then, and the one after it still waits", .timeLimit(.minutes(2)))
    func aWaitingImportCanBeStopped() async throws {
        let first = Fixtures.makeProject(named: "Running \(UUID().uuidString.prefix(8))", texts: ["a"], in: context)
        defer { remove(first) }
        let pipeline = ProjectImportPipeline()
        let vision = self.vision
        var order: [String] = []
        var isFirstDone = false

        let running = Task {
            try await pipeline.addPages(to: first, engine: vision) {
                order.append("first")
                while !isFirstDone { try await Task.sleep(for: .milliseconds(5)) }
                order.append("first done")
                return []
            }
        }
        while order.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let waiting = Task {
            try await pipeline.importQueuedProject(engine: vision) {
                order.append("stopped")
                return nil
            }
        }
        while pipeline.pendingProjects.isEmpty { await Task.yield() }
        let last = Task {
            try await pipeline.addPages(to: first, engine: vision) {
                order.append("last")
                return []
            }
        }
        await Task.yield()

        waiting.cancel()
        // The first is still at it.
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        #expect(pipeline.pendingProjects.isEmpty)
        #expect(order == ["first"])
        // Time for the last one to jump the queue, if it were going to.
        try await Task.sleep(for: .milliseconds(200))
        #expect(order == ["first"])

        isFirstDone = true
        try await running.value
        try await last.value
        #expect(order == ["first", "first done", "last"])
    }

    @Test("Nothing is inserted for a new project when the store takes nothing")
    func aNewProjectAsksTheStoreFirst() async throws {
        let name = "Refused \(UUID().uuidString.prefix(8))"
        let pipeline = ProjectImportPipeline(recordDevice: { _ in false })
        await #expect(throws: PageSeparationError.self) {
            try await pipeline.createProject(named: name, images: Self.smallScans(1), engine: vision)
        }
        #expect(!context.insertedModelsArray.contains { ($0 as? Document)?.name == name })
        #expect(try context.fetch(FetchDescriptor<Document>()).allSatisfy { $0.name != name })
    }

    @Test("An import writes nothing once the store is off limits, and doesn't fail", .timeLimit(.minutes(2)))
    func anImportWaitsWhileTheStoreIsOffLimits() async throws {
        let document = Fixtures.makeProject(named: "Off limits \(UUID().uuidString.prefix(8))", texts: ["one"], in: context)
        defer { remove(document) }
        let engine = modelServer

        var isUsable = true
        let pipeline = ProjectImportPipeline(isStoreUsable: { isUsable }, makeTranscriber: { _ in
            FakeModel {
                isUsable = false
                return "FIRST as the model reads it"
            }
        })
        let addition = Task { try await pipeline.addPages(to: document, images: [(data: Self.textScan("FIRST"), fileName: "a.jpg")], engine: engine) }
        while isUsable { try await Task.sleep(for: .milliseconds(20)) }
        // Time enough for the answer to be written, if it were going to be.
        try await Task.sleep(for: .seconds(1))

        #expect(Fixtures.sortedPages(of: document).map(\.recognitionState) == [.recognized, .pending])
        #expect(pipeline.isImporting(document))
        #expect(pipeline.notices.isEmpty)

        addition.cancel()
        await #expect(throws: CancellationError.self) { try await addition.value }
    }

    @Test("Both pages of a separated scan are read from the scan as it was imported, and it is optimized after that")
    func aSharedScanIsOptimizedLast() async throws {
        let document = Fixtures.makeProject(named: "Optimized \(UUID().uuidString.prefix(8))", texts: ["there before"], in: context)
        defer { remove(document) }
        let original = Fixtures.jpegData(Fixtures.spreadImage())
        var storedWhenRead: [Int?] = []
        let pipeline = ProjectImportPipeline(optimizesImages: { true }, makeTranscriber: { _ in
            FakeModel {
                storedWhenRead.append(document.unwrappedSharedScans.first?.imageData?.count)
                return "HEADING the quick brown fox jumps over the lazy dog"
            }
        })
        try await pipeline.addPages(to: document, images: [(data: original, fileName: "spread.jpg")], engine: modelServer)

        #expect(storedWhenRead == [original.count, original.count])
        let stored = try #require(document.unwrappedSharedScans.first?.imageData)
        #expect(stored.count < original.count)
        #expect(document.cachedStorageBytes < Int64(original.count) * 2)
    }

    @Test("A page that was read by hand while the import waited is left alone, and counted", .timeLimit(.minutes(2)))
    func aPageReadByHandIsCounted() async throws {
        let name = "By hand \(UUID().uuidString.prefix(8))"
        let context = self.context
        let engine = EngineChoice {
            while true {
                await Task.yield()
                guard let document = try? context.fetch(FetchDescriptor<Document>()).first(where: { $0.name == name }),
                      let page = Fixtures.sortedPages(of: document).first, page.visionTranscript != nil else { continue }
                page.plainText = "typed by hand"
                page.recognitionState = .recognized
                return .default
            }
        }
        var fractions: [Double] = []
        let uuid = try await ProjectImportPipeline().createProject(
            named: name,
            images: [(data: Self.textScan("FIRST"), fileName: "a.jpg"), (data: Self.textScan("SECOND"), fileName: "b.jpg")],
            engine: engine
        ) { fractions.append($0) }
        let document = try #require(ProjectMaintenance.document(uuid: uuid, context: context))
        defer { remove(document) }

        #expect(Fixtures.sortedPages(of: document).first?.plainText == "typed by hand")
        #expect(fractions == [0.5, 1])
    }
}

@Suite("The import journal after an interruption")
struct ImportJournalRecoveryTests {

    private func entry() -> ImportJournal.Entry {
        ImportJournal.Entry(configuration: .default, smartSeparate: false, optimize: false, isNewProject: true, placeholderName: nil)
    }

    @Test func aPageTheAppEndedOnGoesLastAndIsGivenUpTheSecondTime() {
        let pages = [UUID(), UUID(), UUID()]
        var entry = entry()

        // Nothing was being read.
        #expect(ImportJournal.pageToGiveUp(in: &entry, pending: pages) == nil)
        #expect(entry.interruptedPageIDs == nil)

        // The first time may have been anything, someone quitting included.
        entry.currentPageID = pages[0]
        #expect(ImportJournal.pageToGiveUp(in: &entry, pending: pages) == nil)
        #expect(entry.interruptedPageIDs == [pages[0]])
        #expect(entry.currentPageID == nil)

        // Another page is not the same page again.
        entry.currentPageID = pages[1]
        #expect(ImportJournal.pageToGiveUp(in: &entry, pending: pages) == nil)
        #expect(entry.interruptedPageIDs == [pages[0], pages[1]])

        entry.currentPageID = pages[0]
        #expect(ImportJournal.pageToGiveUp(in: &entry, pending: pages) == pages[0])
        #expect(entry.interruptedPageIDs == [pages[1]])

        // A page that was read after all isn't to blame for anything.
        entry.currentPageID = pages[1]
        #expect(ImportJournal.pageToGiveUp(in: &entry, pending: [pages[2]]) == nil)
        #expect(entry.interruptedPageIDs == [pages[1]])
    }

    /// Several pages are looked at together, and any of them may be what ended the app. Read by themselves the next time, only the one that does it again is given up on.
    @Test func pagesLookedAtTogetherAreSuspectedTogether() throws {
        let defaults = Fixtures.defaults("ImportJournalRecovery-ahead")
        let project = UUID()
        let pages = [UUID(), UUID(), UUID(), UUID()]
        ImportJournal.set(entry(), for: project, in: defaults)
        ImportJournal.setCurrentPage(pages[0], ahead: [pages[1], pages[2]], for: project, in: defaults)
        var entry = try #require(ImportJournal.load(from: defaults)[project])

        #expect(ImportJournal.pageToGiveUp(in: &entry, pending: pages) == nil)
        #expect(entry.interruptedPageIDs == [pages[1], pages[2], pages[0]])
        #expect(entry.currentPageID == nil && entry.aheadPageIDs == nil)

        // The second one it was.
        entry.currentPageID = pages[1]
        #expect(ImportJournal.pageToGiveUp(in: &entry, pending: pages) == pages[1])
        #expect(entry.interruptedPageIDs == [pages[2], pages[0]])

        // Ended with nothing being read but a page ahead, which has been read since.
        var other = self.entry()
        other.aheadPageIDs = [pages[3]]
        #expect(ImportJournal.pageToGiveUp(in: &other, pending: [pages[0]]) == nil)
        #expect(other.interruptedPageIDs == nil && other.aheadPageIDs == nil)
    }

    @Test func quittingSaysNothingAboutThePagesBeingRead() throws {
        let defaults = Fixtures.defaults("ImportJournalRecovery-quit")
        let project = UUID()
        let (suspect, pages) = (UUID(), [UUID(), UUID()])
        var entry = entry()
        entry.interruptedPageIDs = [suspect]
        ImportJournal.set(entry, for: project, in: defaults)
        ImportJournal.setCurrentPage(pages[0], ahead: [pages[1]], for: project, in: defaults)

        ImportJournal.forgetPagesBeingRead(in: defaults)
        var stored = try #require(ImportJournal.load(from: defaults)[project])
        #expect(ImportJournal.pageToGiveUp(in: &stored, pending: pages + [suspect]) == nil)
        #expect(stored.interruptedPageIDs == [suspect])
    }

    @Test func aPageThatIsReadStartsTheCountOfLaunchesOver() throws {
        let defaults = Fixtures.defaults("ImportJournalRecovery-count")
        let project = UUID()
        let page = UUID()
        var entry = entry()
        entry.resumeCount = 2
        entry.interruptedPageIDs = [page]
        ImportJournal.set(entry, for: project, in: defaults)

        ImportJournal.setCurrentPage(page, for: project, in: defaults)
        var stored = try #require(ImportJournal.load(from: defaults)[project])
        #expect(stored.currentPageID == page)
        #expect(stored.resumeCount == 2)

        ImportJournal.markPageDone(page, for: project, in: defaults)
        stored = try #require(ImportJournal.load(from: defaults)[project])
        #expect(stored.currentPageID == nil)
        #expect(stored.resumeCount == nil)
        #expect(stored.interruptedPageIDs == nil)
    }

    @Test func pagesTakenOutAgainAreMissedOnlyWhenTheyAreBack() throws {
        let defaults = Fixtures.defaults("ImportJournalRecovery-takenOut")
        let project = UUID()
        var entry = entry()
        entry.isNewProject = false
        entry.expectedPageCount = 103
        entry.pagesInserted = false
        ImportJournal.set(entry, for: project, in: defaults)

        // The app ended while they were going in.
        #expect(entry.lacksPages(pagesPresent: 3))
        #expect(entry.lacksPages(pagesPresent: 19))
        #expect(!entry.lacksPages(pagesPresent: 103))

        // Not all could go in, which the user has been told.
        ImportJournal.markPagesTakenOut(leaving: 3, for: project, in: defaults)
        let stored = try #require(ImportJournal.load(from: defaults)[project])
        #expect(!stored.lacksPages(pagesPresent: 3))
        // The app quit before that was saved.
        #expect(stored.lacksPages(pagesPresent: 19))
    }

    @Test func importsThatNeverStartedAreNamedAtTheNextLaunch() throws {
        let defaults = Fixtures.defaults("ImportJournalRecovery-waiting")
        let earlierRun = UUID()
        _ = ImportJournal.addWaiting("Lease.pdf", run: earlierRun, in: defaults)
        let finished = ImportJournal.addWaiting("Bylaws.pdf", run: earlierRun, in: defaults)
        _ = ImportJournal.addWaiting("12 photos", run: earlierRun, in: defaults)
        ImportJournal.removeWaiting(finished, from: defaults)
        // Queued by the run that is asking: it is going to happen.
        _ = ImportJournal.addWaiting("Minutes.pdf", in: defaults)

        let abandoned = ImportJournal.takeAbandoned(in: defaults)
        #expect(abandoned == ["Lease.pdf", "12 photos"])
        // Said once.
        #expect(ImportJournal.takeAbandoned(in: defaults).isEmpty)

        let notice = try #require(ProjectImportPipeline.neverStartedNotice(for: abandoned))
        #expect(notice.message.contains("Lease.pdf\n12 photos"))
        #expect(ProjectImportPipeline.neverStartedNotice(for: []) == nil)
    }
}
