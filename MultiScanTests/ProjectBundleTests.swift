//
//  ProjectBundleTests.swift
//  MultiScanTests
//
//  Project bundles: that a project comes back out of one as it went in, that a damaged file is refused, and that a file made to do harm does none (ProjectBundle.swift, ProjectBundleExport.swift, ProjectBundleImport.swift).
//

import CoreGraphics
import Foundation
import SwiftData
import Testing
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import MultiScan

@Suite("Project bundles")
struct ProjectBundleTests {
    private typealias BundleError = ProjectBundle.BundleError

    private var context: ModelContext { AppModelContainer.shared.mainContext }

    // MARK: Fixtures

    private static func file(_ name: String = "Project") -> URL {
        // By this name the app clears it away the next time it starts.
        let folder = ImportScratch.unusedURL()
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "\(name).\(ProjectBundle.fileExtension)")
    }

    private static func picture(_ shade: CGFloat = 0.5, width: Int = 60, height: Int = 80) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: shade, green: shade, blue: 0.4, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return Fixtures.jpegData(context.makeImage()!)
    }

    private static func layout(x: Double = 0.1) -> VisionDocumentLayout {
        let box = NormalizedBox(x: x, y: 0.1, width: 0.5, height: 0.1)
        return VisionDocumentLayout(imageWidth: 60, imageHeight: 80, transcript: "Hello", title: nil, paragraphs: [.init(text: "Hello", box: box, lines: [.init(text: "Hello", box: box)])], tables: [], lists: [], languages: [])
    }

    private static let created = Date(timeIntervalSince1970: 1_600_000_000)
    private static let edited = Date(timeIntervalSince1970: 1_650_000_000.25)

    /// A project with something of everything a page can have: six pages, two of them halves of one scan.
    private func makeRichProject(named name: String) throws -> Document {
        let document = Document(name: name, totalPages: 6)
        document.createdAt = Self.created
        document.emoji = "📚"
        context.insert(document)
        let scan = SharedScan(imageData: Self.picture(0.9, width: 120), originalFileName: "spread.jpg", document: document)
        context.insert(scan)

        for number in 1...6 {
            let page = Page(pageNumber: number, text: "Text of page \(number)", imageData: (3...4).contains(number) ? nil : Self.picture(CGFloat(number) / 10), originalFileName: "page \(number).jpg", visionTranscript: "Vision \(number)", ocrEngine: "server:qwen3-vl-8b")
            page.thumbnailData = Self.picture(0.2, width: 30, height: 40)
            page.document = document
            document.pages?.append(page)
            page.createdAt = Self.created.addingTimeInterval(Double(number))
            page.lastModified = Self.created.addingTimeInterval(Double(number))
            if (3...4).contains(number) {
                page.splitPosition = number - 2
                page.sharedScan = scan
                page.imageCrop = CGRect(x: number == 3 ? 0 : 0.5, y: 0, width: 0.5, height: 1)
            }
        }
        let pages = Fixtures.sortedPages(of: document)
        pages[0].isDone = true
        pages[0].rotation = 90
        pages[0].increaseContrast = true
        pages[1].chapterMark = ChapterMark(title: "Chapter One", isAutomatic: false)
        pages[1].increaseBlackPoint = true
        pages[1].visionLayoutData = Self.layout().encoded()
        pages[5].recognitionState = .pending
        pages[5].richTextData = nil
        pages[5].plainText = ""

        // Text with an illustration and a table in it.
        let capture = PageCapture(page: pages[4], imageData: Self.picture(0.7), thumbnailData: Self.picture(0.7, width: 20, height: 20), normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), pixelSize: CGSize(width: 60, height: 80), isDraft: true)
        context.insert(capture)
        pages[4].captures?.append(capture)
        let text = NSMutableAttributedString(string: "Before ", attributes: [.font: PageTextStyle.storageFont])
        text.append(NSAttributedString(string: "bold", attributes: [.font: PageTextStyle.storageFont.applyingTraits(bold: true, italic: false)]))
        InlineAttachments.appendReference(to: try #require(capture.uuid), in: text)
        text.append(InlineAttachments.attributedString(for: try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: [["a", "b"], ["c", "d"]]))), font: PageTextStyle.storageFont))
        pages[4].attributedText = text
        pages[4].lastModified = Self.edited
        pages[4].plainTextUpdatedAt = Self.edited

        document.lastModified = Self.edited
        document.printedNumbering = PrintedNumberingPlan(ranges: [
            PrintedNumberingRange(startPageID: nil, style: .roman),
            PrintedNumberingRange(startPageID: pages[2].uuid, style: .arabic, startValue: 41)
        ], unnumberedPageIDs: [try #require(pages[3].uuid)])
        document.recalculateStorageSize()
        try context.save()
        return document
    }

    private func project(named name: String, otherThan original: Document? = nil) throws -> Document {
        try #require(try context.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.name == name })).first { $0 !== original })
    }

    private func count(ofProjectsNamed name: String) throws -> Int {
        try context.fetchCount(FetchDescriptor<Document>(predicate: #Predicate { $0.name == name }))
    }

    private static func manifest(pages: [ProjectBundle.PageRecord], scans: [ProjectBundle.ScanRecord] = [], name: String = "Crafted") -> ProjectBundle.Manifest {
        ProjectBundle.Manifest(project: ProjectBundle.ProjectRecord(name: name, createdAt: created, lastModified: edited, usesDetectedPageNumbers: false), pages: pages, scans: scans)
    }

    private static func record(image: Int? = nil, text: Int? = nil) -> ProjectBundle.PageRecord {
        ProjectBundle.PageRecord(id: UUID(), createdAt: created, lastModified: created, isDone: false, rotation: 0, increaseContrast: false, increaseBlackPoint: false, isChapterAutomatic: false, splitPosition: 0, recognitionState: 0, printedNumberOrigin: 0, image: image, text: text, captures: [])
    }

    /// Writes a bundle nobody's export would.
    private static func write(_ blobs: [Data], name: String = "Crafted", manifest: ProjectBundle.Manifest) throws -> URL {
        let url = file(name)
        var writer = try ProjectBundle.Writer(writingTo: url)
        for blob in blobs { _ = try writer.append(blob) }
        try writer.finish(manifest)
        return url
    }

    private static func firstPage(of url: URL) async throws -> BundledPage {
        let batch = try await BundledProject.open(url).batch(from: 0, having: [])
        return try #require(batch.pages.first)
    }

    // MARK: There and back

    @Test func aProjectComesBackAsItWas() async throws {
        let name = "Round trip \(UUID())"
        let original = try makeRichProject(named: name)
        let url = Self.file(name)
        try ProjectBundleSource(original).write(to: url)

        await ProjectImportPipeline().importProjects(from: [url])

        let copy = try project(named: name, otherThan: original)
        #expect(copy.uuid != original.uuid)
        #expect(copy.createdAt == Self.created)
        #expect(copy.lastModifiedDate == Self.edited)
        #expect(copy.lastModifiedDate == original.lastModifiedDate)
        #expect(copy.emoji == "📚")
        #expect(copy.totalPages == 6)
        #expect(copy.isFromBundle)
        #expect(copy.rereadingModel == nil)
        #expect(!original.isFromBundle)
        #expect(!copy.isAwaitingCloudData)

        let (before, after) = (Fixtures.sortedPages(of: original), Fixtures.sortedPages(of: copy))
        #expect(after.map(\.pageNumber) == Array(1...6))
        #expect(Set(before.compactMap(\.uuid)).isDisjoint(with: after.compactMap(\.uuid)))
        for (old, new) in zip(before, after) {
            // To the byte.
            #expect(new.sourceImageData == old.sourceImageData)
            #expect(new.thumbnailData == old.thumbnailData)
            #expect(new.visionLayoutData == old.visionLayoutData)
            if old.unwrappedCaptures.isEmpty { #expect(new.richTextData == old.richTextData) }
            #expect(new.plainText == old.plainText)
            #expect(new.visionTranscript == old.visionTranscript)
            #expect(new.ocrEngine == "server:qwen3-vl-8b")
            #expect(new.originalFileName == old.originalFileName)
            #expect(new.createdAt == old.createdAt)
            #expect(new.lastModified == old.lastModified)
            #expect(new.isTextEditedSinceRead == old.isTextEditedSinceRead)
            #expect(new.isDone == old.isDone)
            #expect(new.rotation == old.rotation)
            #expect(new.increaseContrast == old.increaseContrast)
            #expect(new.increaseBlackPoint == old.increaseBlackPoint)
            #expect(new.chapterMark == old.chapterMark)
            #expect(new.splitPosition == old.splitPosition)
            #expect(new.imageCrop == old.imageCrop)
            #expect(new.recognitionState == old.recognitionState)
        }
        #expect(after[5].richTextData == nil)

        // The two halves share one scan.
        #expect(copy.unwrappedSharedScans.count == 1)
        #expect(after[2].sharedScan === after[3].sharedScan && after[2].sharedScan != nil)
        #expect(after[2].facingPages.first === after[3])
        #expect(after[2].sharedScan?.originalFileName == "spread.jpg")

        // The text knows its illustration by the new identity, and has everything else.
        let (oldCapture, newCapture) = (try #require(before[4].unwrappedCaptures.first), try #require(after[4].unwrappedCaptures.first))
        #expect(newCapture.uuid != oldCapture.uuid)
        #expect(InlineAttachments.captureIDs(in: after[4].attributedText) == [newCapture.uuid])
        #expect(newCapture.imageData == oldCapture.imageData)
        #expect(newCapture.normalizedRect == oldCapture.normalizedRect)
        #expect(newCapture.isDraft)
        #expect(after[4].attributedText.string == before[4].attributedText.string)
        #expect(after[4].plainText.contains("a\tb"))

        // The numbering went along with the pages.
        #expect(before.map { original.pageLabels()[$0.pageNumber].printedLabel } == ["i", "ii", "41", nil, "42", "43"])
        #expect(after.map { copy.pageLabels()[$0.pageNumber].printedLabel } == ["i", "ii", "41", nil, "42", "43"])

        // A page is unread, so there is no complete cache to be had. The figure for the storage is right all the same.
        let figure = copy.cachedStorageBytes
        copy.recalculateStorageSize()
        #expect(copy.cachedStorageBytes == figure)
    }

    /// Each half has a picture of its own then, beside the scan the two share. All of it arrives, and rejoining the pages in the copy still finds the scan.
    @Test func aScanThatWasCutAtASlantComesWithItsHalvesAndAsAWhole() async throws {
        let name = "Slanted \(UUID())"
        let original = try makeRichProject(named: name)
        let halves = Fixtures.sortedPages(of: original)[2...3]
        let cut = ScanCut(top: 0.4, bottom: 0.6)
        for (page, region) in zip(halves, [cut.regions.left, cut.regions.right]) {
            page.imageData = Self.picture(region.minX + 0.3, width: 72)
            page.imageCrop = region
            page.thumbnailData = nil
        }
        halves.first?.sharedScan?.cutLine = cut.line
        original.recalculateStorageSize()
        try context.save()
        let url = Self.file(name)
        let source = try ProjectBundleSource(original)
        try source.write(to: url)
        #expect(try await source.measure() == (try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? Int))
        await ProjectImportPipeline().importProjects(from: [url])

        let copy = try project(named: name, otherThan: original)
        let copied = Fixtures.sortedPages(of: copy)[2...3]
        #expect(copied.map(\.imageData) == halves.map(\.imageData) && copied.allSatisfy { $0.isCutOut && $0.imageSource?.crop == nil })
        #expect(copied.map(\.imageCrop) == halves.map(\.imageCrop))
        #expect(copied.allSatisfy { $0.thumbnailData != nil })
        #expect(copy.unwrappedSharedScans.count == 1)
        #expect(copied.first?.sharedScan?.imageData == halves.first?.sharedScan?.imageData && copied.first?.sharedScan?.cutLine == cut.line)
    }

    @Test func theImportedTextCanBeExportedAtOnce() async throws {
        let name = "Cached \(UUID())"
        let original = Fixtures.makeProject(named: name, texts: ["One", "Two", "Three"], in: context)
        let url = Self.file(name)
        try ProjectBundleSource(original).write(to: url)
        await ProjectImportPipeline().importProjects(from: [url])
        let copy = try project(named: name, otherThan: original)
        #expect(TextExportCacheService.loadFreshCache(from: copy)?.pages.map(\.plainText) == ["One", "Two", "Three"])
    }

    @Test func manyPagesArriveInOrderAndTwice() async throws {
        let name = "Many \(UUID())"
        let original = Fixtures.makeProject(named: name, texts: (1...40).map { "Page \($0)" }, in: context)
        let url = Self.file(name)
        try ProjectBundleSource(original).write(to: url)
        await ProjectImportPipeline().importProjects(from: [url])
        await ProjectImportPipeline().importProjects(from: [url])
        let all = try context.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.name == name }))
        #expect(all.count == 3)
        #expect(Set(all.flatMap(\.unwrappedPages).compactMap(\.uuid)).count == 120)
        for project in all {
            #expect(Fixtures.sortedPages(of: project).map(\.plainText) == (1...40).map { "Page \($0)" })
        }
    }

    @Test func theSizeIsTheSizeOfTheFile() async throws {
        let original = try makeRichProject(named: "Size \(UUID())")
        let url = Self.file()
        let source = try ProjectBundleSource(original)
        try source.write(to: url)
        let size = try #require(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(try await source.measure() == size)
    }

    @Test func anExportThatFailsLeavesTheFileThatWasThere() throws {
        let original = Fixtures.makeProject(named: "Replaced \(UUID())", texts: ["a", "b"], in: context)
        let source = try ProjectBundleSource(original)
        let url = Self.file()
        try source.write(to: url)
        let good = try Data(contentsOf: url)
        // Once more over the same file.
        try source.write(to: url)
        #expect(try ProjectBundle.Reader(url).manifest.pages.count == 2)

        // A page goes away while the project is being written.
        let last = try #require(Fixtures.sortedPages(of: original).last)
        original.pages?.removeAll { $0 === last }
        context.delete(last)
        try context.save()
        #expect(throws: BundleError.projectChanged) { try source.write(to: url) }
        #expect(try Data(contentsOf: url).count == good.count)
        #expect(try ProjectBundle.Reader(url).manifest.pages.count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == [url.lastPathComponent])
    }

    /// The bundle would have one half of the page, and not the other.
    @Test func aPageThatIsSeparatedMeanwhileEndsTheExport() throws {
        let original = try makeRichProject(named: "Separated \(UUID())")
        let source = try ProjectBundleSource(original)
        let part = try ProjectBundleSource(original, only: Set(Fixtures.sortedPages(of: original).prefix(2).map(\.persistentModelID)))
        let page = Fixtures.sortedPages(of: original)[0]
        page.splitPosition = 1
        try context.save()
        #expect(throws: BundleError.projectChanged) { try source.write(to: Self.file()) }
        #expect(throws: BundleError.projectChanged) { try part.write(to: Self.file()) }
        // As it was again, there is nothing in the way.
        page.splitPosition = 0
        try context.save()
        #expect(throws: Never.self) { try source.write(to: Self.file()) }
    }

    /// A page that was inserted twice (StoreSaving.swift) has the same identity both times, and so have its illustrations. The export said nothing, and the file was refused as damaged.
    @Test func pagesWithOneIdentityComeBackAsTwo() async throws {
        let name = "Twins \(UUID())"
        let original = try makeRichProject(named: name)
        let pages = Fixtures.sortedPages(of: original)
        let (page, twin) = (pages[4], pages[5])
        let capture = try #require(page.unwrappedCaptures.first)
        twin.uuid = page.uuid
        twin.recognitionState = .recognized
        twin.attributedText = page.attributedText
        // One on each page, and a second on the first page.
        for owner in [page, twin] {
            let copy = PageCapture(page: owner, imageData: Self.picture(0.3), thumbnailData: nil, normalizedRect: capture.normalizedRect, pixelSize: capture.pixelSize)
            copy.uuid = capture.uuid
            context.insert(copy)
            owner.captures?.append(copy)
        }
        try context.save()

        let url = Self.file(name)
        try ProjectBundleSource(original).write(to: url)
        let pipeline = ProjectImportPipeline()
        await pipeline.importProjects(from: [url])
        #expect(pipeline.notices.isEmpty)
        let copies = Fixtures.sortedPages(of: try project(named: name, otherThan: original))
        #expect(copies.count == 6 && Set(copies.compactMap(\.uuid)).count == 6)
        #expect(copies[4].unwrappedCaptures.count == 2 && copies[5].unwrappedCaptures.count == 1)
        for copy in copies[4...5] {
            let shown = InlineAttachments.captureIDs(in: copy.attributedText)
            #expect(shown.count == 1 && copy.unwrappedCaptures.contains { $0.uuid == shown.first })
        }
    }

    @Test func theExportingProjectIsLeftAlone() throws {
        let original = try makeRichProject(named: "Untouched \(UUID())")
        let before = (original.lastModified, original.unwrappedPages.map(\.lastModified).max())
        try ProjectBundleSource(original).write(to: Self.file())
        #expect(original.lastModified == before.0)
        #expect(original.unwrappedPages.map(\.lastModified).max() == before.1)
        #expect(!original.hasChanges)
    }

    @Test func whatWasWrittenForTheSaveDialogGoesAndNothingElse() throws {
        let files = FileManager.default
        let temporary = ImportScratch.unusedURL()
        defer { try? files.removeItem(at: temporary) }
        func make(_ folder: String, _ name: String) throws -> URL {
            let folder = temporary.appending(path: folder)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: name)
            try Data([1]).write(to: url)
            return url
        }
        let draft = try make("MultiScan Export 1", "Notes.jservicesmultiscan")
        let copy = try make(UUID().uuidString, "Notes.jservicesmultiscan")
        // Another window's, and what isn't an export at all.
        let other = try make(UUID().uuidString, "Ledger.jservicesmultiscan")
        let picture = try make(UUID().uuidString, "Notes.jpg")

        let drafts = BundleDrafts()
        drafts.remove(in: temporary)
        #expect(files.fileExists(atPath: copy.path))
        drafts.note(draft)
        // Where the user wants the file, on the Mac. Never to be touched.
        drafts.note(URL(fileURLWithPath: "/Users/Shared/Wanted.jservicesmultiscan"))
        drafts.remove(in: temporary)
        #expect(!files.fileExists(atPath: draft.path))
        #expect(!files.fileExists(atPath: copy.path))
        #expect(files.fileExists(atPath: other.path))
        #expect(files.fileExists(atPath: picture.path))
    }

    // MARK: Some of the pages

    @Test func someOfThePagesKeepWhatTheyAreCalled() async throws {
        let name = "Parts \(UUID())"
        let original = try makeRichProject(named: name)
        let pages = Fixtures.sortedPages(of: original)
        // Without the page that opens the chapter, and without the one its count begins on.
        let chosen = [pages[0], pages[3], pages[4], pages[5]]
        let source = try ProjectBundleSource(original, only: Set(chosen.map(\.persistentModelID)))
        #expect(source.project.name.hasPrefix(name + " — pages"))
        let url = Self.file()
        try source.write(to: url)
        await ProjectImportPipeline().importProjects(from: [url])

        let copy = try project(named: source.project.name)
        let after = Fixtures.sortedPages(of: copy)
        #expect(after.map(\.plainText) == chosen.map(\.plainText))
        #expect(after.map(\.sectionTitle) == [nil, "Chapter One", nil, nil])
        #expect(after.map { copy.pageLabels()[$0.pageNumber].printedLabel } == ["i", nil, "42", "43"])
        // Half of a scan, and the scan with it.
        #expect(after[1].imageSource?.crop == pages[3].imageCrop)
        #expect(after[1].sourceImageData == pages[3].sourceImageData)
    }

    @Test func numbersWorkedOutFromNeighborsAreWrittenDown() async throws {
        let original = Fixtures.makeProject(named: "Detected \(UUID())", texts: ["a", "b", "c", "d"], in: context)
        let pages = Fixtures.sortedPages(of: original)
        original.usesDetectedPageNumbers = true
        pages[0].printedNumber = "100"
        pages[2].printedNumber = "102"
        try context.save()
        #expect(original.pageLabels()[2].printedLabel == "101")

        let source = try ProjectBundleSource(original, only: [pages[1].persistentModelID, pages[3].persistentModelID])
        #expect(source.pages.map { $0.overrides?.printedNumber } == ["101", nil])
        #expect(source.pages.map { $0.overrides?.printedNumberOrigin } == [.settled, .isNot])
    }

    @Test func aPlanForSomePagesBeginsARangeWhereTheCountBreaks() throws {
        let ids = (0..<6).map { _ in UUID() }
        let plan = ResolvedPrintedNumbering(ranges: [.init(startPage: 1, style: .roman), .init(startPage: 3, style: .arabic, startValue: 1)], unnumberedPages: [4])
        let part = try #require(plan.plan(forPages: [2, 3, 4, 5, 6].map { ($0, ids[$0 - 1]) }))
        #expect(part.ranges.map(\.startPageID) == [ids[1], ids[2]])
        #expect(part.ranges.map(\.startValue) == [2, 1])
        #expect(part.unnumberedPageIDs == [ids[3]])
        #expect(ResolvedPrintedNumbering(ranges: [.init(startPage: 3, style: .arabic)]).plan(forPages: [(1, ids[0]), (2, ids[1])]) == nil)
    }

    // MARK: Added to a project

    @Test func pagesGoInBetweenTheOnesThatAreThere() async throws {
        let source = try makeRichProject(named: "Source \(UUID())")
        let url = Self.file()
        try ProjectBundleSource(source).write(to: url)

        let target = Fixtures.makeProject(named: "Target \(UUID())", texts: ["First", "Second", "Third"], in: context)
        let pages = Fixtures.sortedPages(of: target)
        let ownIDs = pages.map(\.persistentModelID)
        try await ProjectImportPipeline().addBundle(QueuedFiles([url]), to: target, insertion: PageInsertion(.after, pages[0]))

        let after = Fixtures.sortedPages(of: target)
        #expect(after.map(\.pageNumber) == Array(1...9))
        #expect(after.map(\.persistentModelID).filter(ownIDs.contains) == ownIDs)
        #expect(after[0].plainText == "First" && after[7].plainText == "Second")
        #expect(after[1].plainText == "Text of page 1" && after[1].isDone)
        #expect(after[1].ocrEngine == "server:qwen3-vl-8b")
        // The page behind them opens no chapter, and would have become part of theirs.
        #expect(after.allSatisfy { $0.chapterMark == nil })
        #expect(target.totalPages == 9)
        #expect(!target.isFromBundle)
        #expect(target.printedNumberingData == nil)
        #expect(after[5].unwrappedCaptures.count == 1)
        #expect(target.unwrappedSharedScans.count == 1)
    }

    @Test func anAdditionThatCannotBeFinishedLeavesNothing() async throws {
        // More than one batch, with a scan two pages share in the first.
        let source = try makeRichProject(named: "Source \(UUID())")
        for number in 7...40 {
            let page = Page(pageNumber: number, text: "Page \(number)", imageData: nil)
            page.document = source
            source.pages?.append(page)
        }
        source.totalPages = 40
        try context.save()
        let url = Self.file()
        try ProjectBundleSource(source).write(to: url)

        let target = Fixtures.makeProject(named: "Target \(UUID())", texts: ["First", "Second"], in: context)
        let storage = target.cachedStorageBytes
        var asked = 0
        let pipeline = ProjectImportPipeline(makeSureItCanBeSaved: { document, _, _, _ in
            guard document === target else { return }
            asked += 1
            if asked > 1 { throw PageSeparationError.notEnoughSpace }
        })
        await #expect(throws: ProjectImportPipeline.ImportError.self) {
            try await pipeline.addBundle(QueuedFiles([url]), to: target)
        }
        #expect(asked == 2)
        #expect(Fixtures.sortedPages(of: target).map(\.plainText) == ["First", "Second"])
        #expect(target.totalPages == 2)
        #expect(target.unwrappedSharedScans.isEmpty)
        #expect(target.cachedStorageBytes == storage)
        // In the store as well. (Not `hasChanges`: other tests use the same context at the same time.)
        let (id, store) = (target.persistentModelID, ModelContext(AppModelContainer.shared))
        #expect(try store.fetchCount(FetchDescriptor<Page>(predicate: Page.isPage(ofProject: id))) == 2)
        #expect(try store.fetchCount(FetchDescriptor<SharedScan>(predicate: SharedScan.isScan(ofProject: id))) == 0)
    }

    @Test func aProjectThatCannotBeFinishedIsNotLeftBehind() async throws {
        let name = "Unfinished \(UUID())"
        let original = Fixtures.makeProject(named: name, texts: (1...40).map { "Page \($0)" }, in: context)
        let url = Self.file(name)
        try ProjectBundleSource(original).write(to: url)
        var asked = 0
        let pipeline = ProjectImportPipeline(makeSureItCanBeSaved: { document, _, _, _ in
            guard document.name == name else { return }
            asked += 1
            if asked > 1 { throw PageSeparationError.notEnoughSpace }
        })
        await pipeline.importProjects(from: [url])
        #expect(asked == 2)
        #expect(try count(ofProjectsNamed: name) == 1)
        #expect(pipeline.notices.count == 1)
        #expect(pipeline.notices.first?.title.contains(name) == true)
    }

    // MARK: Files that aren't whole

    @Test func aFileThatIsCutOffIsRefused() throws {
        let url = Self.file()
        try ProjectBundleSource(try makeRichProject(named: "Cut \(UUID())")).write(to: url)
        let whole = try Data(contentsOf: url)
        #expect(throws: Never.self) { try ProjectBundle.Reader(url) }
        for length in [0, 5, 31, 60, whole.count / 2, whole.count - 57, whole.count - 1] {
            try whole.prefix(length).write(to: url)
            #expect(throws: length == 5 ? BundleError.notABundle : .incomplete, "\(length) bytes") { try ProjectBundle.Reader(url) }
        }
        // Longer than it was.
        try (whole + Data([0])).write(to: url)
        #expect(throws: BundleError.incomplete) { try ProjectBundle.Reader(url) }
    }

    @Test func aChangedByteIsNoticedWhereverItIs() async throws {
        let url = Self.file()
        try ProjectBundleSource(try makeRichProject(named: "Changed \(UUID())")).write(to: url)
        let whole = try Data(contentsOf: url)
        var refused = 0
        let places = Array(stride(from: 0, to: whole.count, by: max(1, whole.count / 150))) + Array((whole.count - 56)..<whole.count)
        for place in places {
            var changed = whole
            changed[place] ^= 0x10
            try changed.write(to: url)
            do {
                let project = try await BundledProject.open(url)
                _ = try await project.batch(from: 0, having: [])
                Issue.record("Nobody noticed byte \(place)")
            } catch is BundleError {
                refused += 1
            }
        }
        #expect(refused == places.count)
    }

    @Test func otherFilesAndNewerVersionsSayWhatTheyAre() throws {
        let url = Self.file()
        try Self.picture().write(to: url)
        #expect(throws: BundleError.notABundle) { try ProjectBundle.Reader(url) }

        let bundle = try Self.write([], manifest: Self.manifest(pages: [Self.record()]))
        let whole = try Data(contentsOf: bundle)
        for (place, value) in [(8, UInt8(2)), (12, 1)] {
            var newer = whole
            newer[place] = value
            try newer.write(to: url)
            #expect(throws: BundleError.madeByNewerVersion) { try ProjectBundle.Reader(url) }
        }
    }

    // MARK: Files that mean harm

    @Test func aManifestThatDoesNotFitTheFileIsRefused() throws {
        let picture = Self.picture()
        // The same picture for two pages, a blob that isn't there, a scan that isn't there, no pages, two pages with one identity.
        var withoutScan = Self.record()
        withoutScan.scan = 0
        let twin = Self.record()
        let manifests = [
            Self.manifest(pages: [Self.record(image: 0), Self.record(image: 0)]),
            Self.manifest(pages: [Self.record(image: 0, text: 0)]),
            Self.manifest(pages: [Self.record(image: 1)]),
            Self.manifest(pages: [Self.record(image: -1)]),
            Self.manifest(pages: [withoutScan]),
            Self.manifest(pages: []),
            Self.manifest(pages: [twin, twin]),
        ]
        for manifest in manifests {
            let url = try Self.write([picture], manifest: manifest)
            #expect(throws: BundleError.damaged) { try ProjectBundle.Reader(url) }
        }
    }

    @Test func lengthsThatOverflowAreRefused() throws {
        let url = try Self.write([Data(count: 100)], manifest: Self.manifest(pages: [Self.record(image: 0)]))
        let whole = try Data(contentsOf: url)
        for place in [whole.count - 56, whole.count - 48] {
            for value in [UInt64.max, UInt64(Int.max), 1 << 40] {
                var changed = whole
                withUnsafeBytes(of: value.littleEndian) { changed.replaceSubrange(place..<place + 8, with: $0) }
                try changed.write(to: url)
                #expect(throws: BundleError.damaged) { try ProjectBundle.Reader(url) }
            }
        }
    }

    @Test func whatIsNoPictureIsLeftOut() async throws {
        let name = "No picture \(UUID())"
        let url = try Self.write([Data("not a picture".utf8), Self.picture()], name: name, manifest: Self.manifest(pages: [Self.record(image: 0), Self.record(image: 1)], name: name))
        let pipeline = ProjectImportPipeline()
        await pipeline.importProjects(from: [url])
        let pages = Fixtures.sortedPages(of: try project(named: name))
        #expect(pages.map { $0.imageData == nil } == [true, false])
        // Made, since the bundle has none.
        #expect(pages[1].thumbnailData != nil)
        #expect(pipeline.notices.count == 1)
    }

    @Test func numbersOutOfRangeAreBroughtIntoIt() async throws {
        var record = Self.record()
        record.createdAt = Date.distantFuture
        record.lastModified = Date(timeIntervalSince1970: -5)
        record.rotation = 77
        record.splitPosition = 9
        record.crop = [-5, 1e300, 7, 0]
        record.recognitionState = 99
        record.printedNumberOrigin = 12
        record.printedNumber = "<b>"
        record.engine = "server:\u{202E}evil\nmodel" + String(repeating: "x", count: 5000)
        record.fileName = "scan\u{202E}gpj.exe\u{0}\n"
        record.chapterTitle = " \n "
        let page = try await Self.firstPage(of: try Self.write([], manifest: Self.manifest(pages: [record])))
        #expect(page.createdAt <= Date() && page.createdAt > Self.edited)
        #expect(page.lastModified <= Date() && page.lastModified > Self.edited)
        #expect(page.rotation == 0)
        #expect(page.splitPosition == 0)
        let crop = try #require(page.crop)
        #expect(NormalizedGeometry.unit.contains(crop) && crop.width > 0 && crop.height > 0)
        #expect(page.recognitionState == .recognized)
        #expect(page.printedNumberOrigin == .detected)
        #expect(page.printedNumber == nil)
        #expect(page.engine?.hasPrefix("server:evil model") == true && page.engine!.count <= 200)
        #expect(page.fileName == "scangpj.exe")
        #expect(page.chapterMark == nil)
    }

    @Test func aProjectCannotComeFromTheFuture() async throws {
        var manifest = Self.manifest(pages: [Self.record()], name: "\n")
        manifest.project.createdAt = .distantFuture
        manifest.project.lastModified = .distantFuture
        manifest.project.emoji = "a" + String(repeating: "\u{0301}", count: 10_000)
        let project = try await BundledProject.open(try Self.write([], manifest: manifest))
        #expect(project.createdAt <= Date())
        #expect(project.lastModified <= Date())
        #expect(project.emoji == nil)
        #expect(!project.name.isEmpty && project.name != "\n")
    }

    @Test func aLayoutWithImpossiblePlacesIsLeftOut() async throws {
        for (x, isKept) in [(0.1, true), (Double.nan, false), (.infinity, false), (1e300, false)] {
            var record = Self.record()
            record.layout = 0
            let url = try Self.write([try #require(Self.layout(x: x).encoded())], manifest: Self.manifest(pages: [record]))
            let layout = try await Self.firstPage(of: url).layoutData
            #expect((layout != nil) == isKept, "\(x)")
        }
    }

    @Test func textKeepsOnlyWhatTheAppPutsThere() async throws {
        let font: [NSAttributedString.Key: Any] = [.font: PageTextStyle.storageFont]
        let text = NSMutableAttributedString(string: "Words ", attributes: font)
        text.append(NSAttributedString(string: "web", attributes: font.merging([.link: URL(string: "https://example.com")!]) { $1 }))
        text.append(NSAttributedString(string: "file", attributes: font.merging([.link: URL(string: "file:///etc/passwd")!]) { $1 }))
        // Somebody else's illustration, and a file.
        InlineAttachments.appendReference(to: UUID(), in: text)
        let attachment = NSTextAttachment()
        attachment.fileWrapper = FileWrapper(directoryWithFileWrappers: ["run.command": FileWrapper(regularFileWithContents: Data("rm".utf8))])
        attachment.fileWrapper?.preferredFilename = "Folder"
        text.append(NSAttributedString(attachment: attachment))
        text.append(NSAttributedString(string: "end", attributes: font))

        let page = try await Self.firstPage(of: try Self.write([try #require(RichTextArchiver.rtfdData(from: text))], manifest: Self.manifest(pages: [Self.record(text: 0)])))
        let read = RichTextArchiver.attributedString(from: page.richTextData)
        #expect(!RichTextArchiver.containsAttachments(read))
        #expect(page.plainText.hasPrefix("Words webfile") && page.plainText.hasSuffix("end"))
        var links: [String] = []
        read.enumerateAttribute(.link, in: NSRange(location: 0, length: read.length)) { value, _, _ in
            if let value { links.append((value as? URL)?.absoluteString ?? "\(value)") }
        }
        #expect(links.map { $0.hasPrefix("https://example.com") } == [true])
    }

    @Test func aTableWithRowsOfDifferentLengthsIsEvenedOut() async throws {
        let ragged = Data(#"{"version":1,"rows":[["a"],["b","c","d"],[]],"hasHeaderRow":true}"#.utf8)
        let attachment = NSTextAttachment(data: ragged, ofType: InlineAttachments.tableTypeIdentifier)
        let wrapper = FileWrapper(regularFileWithContents: ragged)
        wrapper.preferredFilename = "table.\(InlineAttachments.tableFileExtension)"
        attachment.fileWrapper = wrapper
        let text = InlineAttachments.attributedString(for: attachment, font: PageTextStyle.storageFont)
        let page = try await Self.firstPage(of: try Self.write([try #require(RichTextArchiver.rtfdData(from: text))], manifest: Self.manifest(pages: [Self.record(text: 0)])))
        var tables: [TextTableModel] = []
        InlineAttachments.enumerateAttachments(in: RichTextArchiver.attributedString(from: page.richTextData)) { attachment, _ in
            if case .table(let table) = InlineAttachments.kind(of: attachment) { tables.append(table) }
        }
        #expect(tables.map(\.rows) == [[["a", "", ""], ["b", "c", "d"], ["", "", ""]]])
    }

    @Test func textThatCannotBeReadComesFromTheMirror() async throws {
        var record = Self.record(text: 0)
        record.plainText = 1
        let page = try await Self.firstPage(of: try Self.write([Data([1, 2, 3]), Data("The words".utf8)], manifest: Self.manifest(pages: [record])))
        #expect(page.plainText == "The words")
        #expect(RichTextArchiver.attributedString(from: page.richTextData).string == "The words")
    }

    // MARK: In the import queue

    @Test func eachBundleIsAProjectOfItsOwn() async throws {
        let bundles = try ["B", "A"].map { try Self.write([], name: $0, manifest: Self.manifest(pages: [Self.record()])) }
        let picture = Self.file().deletingLastPathComponent().appending(path: "scan.jpg")
        try Self.picture().write(to: picture)
        let plan = await ProjectImportPipeline.plan(for: bundles + [picture])
        #expect(plan.bundles == bundles.reversed())
        #expect(plan.combined == [picture])
        #expect(plan.unsupported.isEmpty)
        #expect(ProjectImportPipeline.isBundle(bundles[0]))
        #expect(!ProjectImportPipeline.isBundle(picture))
    }

    @Test func aDamagedFileIsNamedAndTheNextOneGoesOn() async throws {
        let name = "Whole \(UUID())"
        let whole = try Self.write([], name: name, manifest: Self.manifest(pages: [Self.record()], name: name))
        let damaged = Self.file("Damaged")
        try Data(contentsOf: whole).dropLast(20).write(to: damaged)
        let pipeline = ProjectImportPipeline()
        await pipeline.importProjects(from: [whole, damaged])
        #expect(try count(ofProjectsNamed: name) == 1)
        #expect(pipeline.notices.map(\.message) == [BundleError.incomplete.localizedDescription])
        #expect(pipeline.notices.first?.title.contains("Damaged") == true)
        #expect(pipeline.pendingProjects.isEmpty)
    }

    #if os(iOS)
    @Test func onlyACopyMadeForTheAppIsDeletedAfterwards() throws {
        let folder = ImportScratch.unusedURL()
        defer { try? FileManager.default.removeItem(at: folder) }
        let inbox = folder.appending(path: "Inbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let (delivered, own) = (inbox.appending(path: "a.jservicesmultiscan"), folder.appending(path: "a.jservicesmultiscan"))
        for url in [delivered, own] {
            try Data([1]).write(to: url)
            ProjectImportPipeline.removeDeliveredCopy(url, inbox: inbox)
        }
        #expect(!FileManager.default.fileExists(atPath: delivered.path))
        #expect(FileManager.default.fileExists(atPath: own.path))
    }

    /// AirDrop's copy is in a folder nobody sees.
    @Test func aDeliveredFileGoesHoweverItsImportEnds() async throws {
        let inbox = URL.documentsDirectory.appending(path: "Inbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        func delivered() throws -> URL {
            let url = inbox.appending(path: "\(UUID()).\(ProjectBundle.fileExtension)")
            try Data("not a bundle".utf8).write(to: url)
            return url
        }
        let pipeline = ProjectImportPipeline()
        let damaged = try delivered()
        await pipeline.importProjects(from: [damaged])
        #expect(pipeline.notices.count == 1 && !FileManager.default.fileExists(atPath: damaged.path))

        let called = try delivered()
        let importing = Task { await pipeline.importProjects(from: [called]) }
        while pipeline.pendingProjects.isEmpty, !importing.isCancelled { await Task.yield() }
        pipeline.cancelPending(pipeline.pendingProjects[0].id)
        await importing.value
        #expect(!FileManager.default.fileExists(atPath: called.path))
    }
    #endif

    @Test func anEntryFromBeforeBundlesIsStillRead() throws {
        var entry = ImportJournal.Entry(configuration: .default, smartSeparate: false, optimize: false, isNewProject: true, placeholderName: nil)
        #expect(entry.isBundle == nil)
        let stored = try JSONEncoder().encode(entry)
        #expect(!String(decoding: stored, as: UTF8.self).contains("isBundle"))
        entry.isBundle = true
        #expect(try JSONDecoder().decode(ImportJournal.Entry.self, from: JSONEncoder().encode(entry)).isBundle == true)
    }

    // MARK: Which model reads a page again

    private static let vision = OCREngineOption(title: "Apple Vision", configuration: .default)
    private static let server: OCREngineOption = {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .modelServer
        configuration.serverModelID = "qwen3-vl-8b"
        return OCREngineOption(title: "qwen3-vl-8b", configuration: configuration)
    }()

    /// Chooses with `answer` standing for the user; `nil` closes the sheet.
    private func choose(for document: Document, asksForModel: Bool = false, among options: [OCREngineOption], answer: OCREngineOption?) async throws -> (chosen: OCREngineConfiguration?, wasAsked: Bool) {
        let pipeline = ProjectImportPipeline()
        var wasAsked = false
        let choosing = Task { await pipeline.chooseEngine(forBundled: document, asksForModel: asksForModel, among: options) }
        let watching = Task {
            while !Task.isCancelled {
                if pipeline.engineRequest != nil {
                    wasAsked = true
                    if let answer { pipeline.answerEngineRequest(with: answer.configuration, remembering: false) } else { pipeline.dismissEngineRequest() }
                    return
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let chosen = await choosing.value
        watching.cancel()
        await watching.value
        return (chosen, wasAsked)
    }

    @Test func aProjectFromABundleAsksOnceAndKeepsTheAnswer() async throws {
        let document = Fixtures.makeProject(named: "Asks \(UUID())", texts: ["a", "b"], in: context)
        document.isFromBundle = true
        document.unwrappedPages.forEach { $0.ocrEngine = "server:other" }
        #expect(document.asksForRereadingModel)

        // Closed without an answer: nothing is read, and the next time it is asked again.
        var result = try await choose(for: document, among: [Self.vision, Self.server], answer: nil)
        #expect(result.chosen == nil && result.wasAsked)
        #expect(document.asksForRereadingModel)

        result = try await choose(for: document, among: [Self.vision, Self.server], answer: Self.server)
        #expect(result.chosen?.serverModelID == "qwen3-vl-8b" && result.wasAsked)
        #expect(document.rereadingModel == "server:qwen3-vl-8b")
        #expect(!document.asksForRereadingModel)

        result = try await choose(for: document, among: [Self.vision, Self.server], answer: Self.vision)
        #expect(result.chosen?.kind == .modelServer && !result.wasAsked)

        // With Option held.
        result = try await choose(for: document, asksForModel: true, among: [Self.vision, Self.server], answer: Self.vision)
        #expect(result.chosen?.kind == .vision && result.wasAsked)
        #expect(document.rereadingModel == "vision")

        // Choosing a model says nothing about what read the pages.
        #expect(document.unwrappedPages.allSatisfy { $0.ocrEngine == "server:other" })
    }

    @Test func aModelThisDeviceDoesNotHaveIsAskedAboutAgain() async throws {
        let document = Fixtures.makeProject(named: "Elsewhere \(UUID())", texts: ["a"], in: context)
        document.isFromBundle = true
        document.rereadingModel = "server:somewhere-else"
        // Even with one to choose from: it would replace the text of a better one.
        let result = try await choose(for: document, among: [Self.vision], answer: Self.vision)
        #expect(result.wasAsked)
        #expect(document.rereadingModel == "vision")
    }

    // MARK: Sizes

    @Test(arguments: [
        (0, "1 KB"), (400, "1 KB"), (1_000, "1 KB"), (12_300, "12 KB"), (123_456, "123 KB"), (999_499, "999 KB"),
        (999_600, "1.00 MB"), (48_314_159, "48.31 MB"), (999_990_000, "999.99 MB"), (999_996_000, "1.0 GB"),
        (1_340_000_000, "1.3 GB"), (123_440_000_000, "123.4 GB"), (999_960_000_000, "1.0 TB"), (2_500_000_000_000, "2.5 TB"),
    ])
    func sizesAreWrittenAsAskedFor(bytes: Int, text: String) {
        #expect(BundleSize.text(for: bytes, locale: Locale(identifier: "en_US")) == text)
    }
}
