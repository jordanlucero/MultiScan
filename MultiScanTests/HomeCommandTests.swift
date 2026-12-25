//
//  HomeCommandTests.swift
//  MultiScanTests
//
//  What Home does to whole projects apart from combining them (`ProjectSelectionTests`): deleting them, and optimizing their images one project after another. Also the share of pages reviewed, as the cards show it, and the Debug setting that copies a model folder into place of an older one.
//

import CoreGraphics
import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Deleting projects")
struct ProjectDeletionTests {
    let container = Fixtures.container()

    /// By the project and not by its `uuid`, which a project from before 2.0 can still be without.
    @Test func deletesWhatIsThereWithOrWithoutAnIdentity() async throws {
        let context = container.mainContext
        let kept = Fixtures.makeProject(named: "Kept", texts: ["a"], in: context)
        let nameless = Fixtures.makeProject(named: "No identity", texts: ["b"], in: context)
        nameless.uuid = nil
        let gone = Fixtures.makeProject(named: "Gone", texts: ["c"], in: context)
        try context.save()

        let id = gone.persistentModelID
        let elsewhere = ModelContext(container)
        elsewhere.delete(try #require(try elsewhere.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.persistentModelID == id })).first))
        try elsewhere.save()

        #expect(try await ProjectMaintenance.delete([gone, nameless], context: context) == 1)
        #expect(try ModelContext(container).fetch(FetchDescriptor<Document>()).map(\.name) == ["Kept"])
        #expect(kept.isLive)
    }

    @Test func aStoreThatCannotBeWrittenKeepsTheProjects() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "deleting-\(UUID().uuidString)")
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
        Fixtures.makeProject(texts: ["one"], in: writable.mainContext)
        let readOnly = try open(allowsSave: false)
        let document = try #require(try readOnly.mainContext.fetch(FetchDescriptor<Document>()).first)

        await #expect(throws: LibraryWriteError.self) {
            try await ProjectMaintenance.delete([document], context: readOnly.mainContext)
        }
        container.mainContext.saveOrReport() // The status is the app's, and other tests look at it.
        // Not deleted here either, waiting for a save that would do it after all.
        #expect(document.isLive)
    }
}

@Suite("Optimizing the images of projects")
struct ImageOptimizerTests {
    let container = Fixtures.container()

    private func scannedProject() throws -> Document {
        let scan = Fixtures.scanImage(width: 600, height: 800, columns: [(0.1, 0.8, "HEADING")])
        let document = Fixtures.makeScannedProject(imageData: try #require(PlatformImage.encode(scan, as: .png, quality: 1)), in: container.mainContext)
        document.recalculateStorageSize()
        try container.mainContext.save()
        return document
    }

    private func finish(_ optimizer: ImageOptimizer, _ documents: [Document]) async {
        while documents.contains(where: optimizer.isOptimizing) { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test(.timeLimit(.minutes(2)))
    func aProjectAskedForDuringAnotherHasItsTurn() async throws {
        let first = try scannedProject(), second = try scannedProject()
        let optimizer = ImageOptimizer()
        let original = try #require(first.unwrappedPages.first?.imageData).count

        optimizer.optimize([first])
        await Task.yield()
        optimizer.optimize([second, first])
        #expect(optimizer.isOptimizing(first) && optimizer.isOptimizing(second))
        await finish(optimizer, [first, second])

        for document in [first, second] {
            #expect(try #require(document.unwrappedPages.first?.imageData).count < original)
            let kept = document.cachedStorageBytes
            document.recalculateStorageSize()
            #expect(document.cachedStorageBytes == kept)
        }

        // Once more: about a percent could be saved again, at the price of some quality each time.
        let optimized = first.unwrappedPages.first?.imageData
        optimizer.optimize([first])
        await finish(optimizer, [first])
        #expect(first.unwrappedPages.first?.imageData == optimized)
    }

    @Test(.timeLimit(.minutes(2)))
    func aProjectDeletedWhileItWaitsIsPassedOver() async throws {
        let first = try scannedProject(), second = try scannedProject(), third = try scannedProject()
        let optimizer = ImageOptimizer()
        optimizer.optimize([first, second, third])
        container.mainContext.delete(second)
        try container.mainContext.save()

        await finish(optimizer, [first, third])
        #expect(!optimizer.isOptimizing(second))
        #expect(try #require(third.unwrappedPages.first?.imageData) == first.unwrappedPages.first?.imageData)
    }

    /// What was saved is taken off once a second, and by then its page can be in another project.
    @Test func whatWasSavedIsTakenOffWhereThePageIsNow() throws {
        let context = container.mainContext
        let first = try scannedProject(), second = try scannedProject(), deleted = try scannedProject()
        let page = try #require(second.unwrappedPages.first)
        let before = first.cachedStorageBytes
        var saved = SavedBytes()
        saved.add(100, for: page, in: second)
        saved.add(20, for: try #require(first.unwrappedPages.first), in: first)
        saved.add(7, for: try #require(deleted.unwrappedPages.first), in: deleted)

        page.document = first
        context.delete(second)
        context.delete(deleted)
        try context.save()
        saved.takeOff(in: context)
        #expect(first.cachedStorageBytes == before - 120)
        // Once.
        saved.takeOff(in: context)
        #expect(first.cachedStorageBytes == before - 120)
    }

    @Test func onlyAWorthwhileSavingReplacesAnImage() {
        #expect(Page.isWorthReplacing(byteCount: 1000, with: 900))
        #expect(!Page.isWorthReplacing(byteCount: 1000, with: 901))
        #expect(!Page.isWorthReplacing(byteCount: 0, with: 10))
    }
}

@Suite("Pages reviewed, in percent")
struct PercentReviewedTests {
    @Test func countsInWholeNumbers() {
        // As fractions these come out as 28.999…, 56.999…, 57.999… and 57.999….
        #expect(Document.percentReviewed(29, of: 100) == 29)
        #expect(Document.percentReviewed(57, of: 100) == 57)
        #expect(Document.percentReviewed(58, of: 100) == 58)
        #expect(Document.percentReviewed(29, of: 50) == 58)
        #expect(Document.percentReviewed(299, of: 300) == 99)
        #expect(Document.percentReviewed(300, of: 300) == 100)
        #expect(Document.percentReviewed(0, of: 0) == 0)
    }
}

#if DEBUG
@Suite("Installing a model folder")
struct ModelFolderTests {
    private func makeModel(_ contents: String, at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try contents.write(to: url.appending(path: "tokenizer.json"), atomically: true, encoding: .utf8)
    }

    @Test func replacesAnOlderCopyAndLeavesAnInstalledOneAlone() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "models-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let models = folder.appending(path: "Models"), export = folder.appending(path: "Export/reader")
        func installed() throws -> String {
            try String(contentsOf: models.appending(path: "reader/tokenizer.json"), encoding: .utf8)
        }

        try makeModel("one", at: export)
        let copy = try await ModelFolder.install(from: export, into: models)
        #expect(try installed() == "one")
        try makeModel("two", at: export)
        _ = try await ModelFolder.install(from: export, into: models)
        #expect(try installed() == "two")

        // The copy itself, chosen again: it isn't deleted to make room for itself.
        #expect(try await ModelFolder.install(from: copy, into: models).path == copy.path)
        #expect(try installed() == "two")

        // A folder that can't be copied leaves the one that is there.
        await #expect(throws: (any Error).self) {
            _ = try await ModelFolder.install(from: folder.appending(path: "Missing/reader"), into: models)
        }
        #expect(try installed() == "two")
        #expect(try FileManager.default.contentsOfDirectory(atPath: models.path) == ["reader"])
    }
}
#endif
