//
//  ImportPlanTests.swift
//  MultiScanTests
//
//  How picked or dropped files are divided into projects on Home, the order files reach OCR in, and what happens to files that can't be read. `ImportPlanTests` stops before recognition (no project is created); `ImportQueueTests` runs one import all the way through, into the hosted app's in-memory store.
//

import Foundation
import CoreGraphics
import ImageIO
import SwiftData
import Testing
import UniformTypeIdentifiers
@testable import MultiScan

@Suite("Import planning")
struct ImportPlanTests {

    // MARK: Dividing the input into projects

    @Test("Each directly picked PDF is its own project; images and folders share one")
    func planDividesInput() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        let scans = try ImportFixtures.folder("Scans", in: directory)
        try ImportFixtures.file("inside.pdf", in: scans)
        let urls = [
            try ImportFixtures.file("b.pdf", in: directory),
            try ImportFixtures.file("photo.jpg", in: directory),
            try ImportFixtures.file("Slides.pptx", in: directory),
            scans,
            try ImportFixtures.file("a.pdf", in: directory),
            try ImportFixtures.file("notes.txt", in: directory),
        ]

        let plan = await ProjectImportPipeline.plan(for: urls)

        // PDFs in filename order, whatever order they were picked in.
        #expect(plan.pdfs.map(\.lastPathComponent) == ["a.pdf", "b.pdf"])
        // The folder stays whole — the PDF inside it is not split out.
        #expect(plan.combined.map(\.lastPathComponent) == ["photo.jpg", "Scans"])
        #expect(plan.unsupported == ["Slides.pptx", "notes.txt"])
    }

    @Test("PDFs are ordered the way Finder orders names")
    func planSortsNumerically() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        let urls = try ["Part 10.pdf", "Part 2.pdf", "part 1.pdf"].map { try ImportFixtures.file($0, in: directory) }
        let plan = await ProjectImportPipeline.plan(for: urls)

        #expect(plan.pdfs.map(\.lastPathComponent) == ["part 1.pdf", "Part 2.pdf", "Part 10.pdf"])
        #expect(plan.combined.isEmpty)
        #expect(plan.unsupported.isEmpty)
    }

    @Test("A package is a file the user dropped, not a folder to look inside")
    func planTreatsPackagesAsFiles() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        let package = try ImportFixtures.folder("Letter.rtfd", in: directory)
        try ImportFixtures.file("image.jpg", in: package)

        let plan = await ProjectImportPipeline.plan(for: [package])
        #expect(plan.unsupported == ["Letter.rtfd"])
        #expect(plan.combined.isEmpty)
    }

    @Test("A file that is gone is classified by its extension")
    func planFallsBackToExtension() async {
        let missing = URL(filePath: "/nonexistent-\(UUID().uuidString)")
        let plan = await ProjectImportPipeline.plan(for: [
            missing.appending(path: "report.pdf"),
            missing.appending(path: "deck.key"),
        ])
        #expect(plan.pdfs.map(\.lastPathComponent) == ["report.pdf"])
        #expect(plan.unsupported == ["deck.key"])
    }

    // MARK: Naming a PDF's project

    @Test("A PDF's project is named after its file")
    func pdfProjectName() {
        #expect(ProjectImportPipeline.projectName(forPDF: URL(filePath: "/tmp/Lease 2024.pdf")) == "Lease 2024")
        #expect(ProjectImportPipeline.projectName(forPDF: URL(filePath: "/tmp/archive.tar.pdf")) == "archive.tar")
    }

    @Test("Scanner and camera names are generic", arguments: [
        "Scan", "Scan 0001", "scan_2026-12-01", "IMG_2231", "Document", "Document (3)", "Untitled",
        "Scanned Document 12", "Adobe Scan Dec 1, 2026", "CamScanner 12-01-2026 14.32", "20261201_143200",
        "Screenshot 2026-12-01 at 10.30.12 AM", "New Document", "doc03418720261201", "Documento escaneado", "Sin título 2",
    ])
    func genericNames(name: String) {
        #expect(ProjectImportPipeline.isGenericFileName(name))
    }

    @Test("Names that say what the file is are kept", arguments: [
        "Lease 2024", "Moby-Dick", "Scan of the Lease", "Tax Return", "IMG_2231 receipts", "Chapter 1", "Contrato de arrendamiento", "Müller Vertrag",
    ])
    func descriptiveNames(name: String) {
        #expect(!ProjectImportPipeline.isGenericFileName(name))
    }

    // MARK: Notices

    @Test("One unsupported file is named in the sentence")
    func singleUnsupportedNotice() throws {
        let notice = try #require(ProjectImportPipeline.unsupportedFilesNotice(for: ["Slides.pptx"]))
        #expect(notice.message.contains("Slides.pptx"))
        #expect(ProjectImportPipeline.unsupportedFilesNotice(for: []) == nil)
    }

    @Test("A long list of unsupported files is cut short")
    func longUnsupportedNotice() throws {
        let names = (1...12).map { "file\($0).docx" }
        let notice = try #require(ProjectImportPipeline.unsupportedFilesNotice(for: names))
        #expect(notice.message.contains("file1.docx"))
        #expect(notice.message.contains("file8.docx"))
        #expect(!notice.message.contains("file9.docx"))
        // The four that were left out are counted.
        #expect(notice.message.contains("4"))
    }

    @Test("A failure names its file in the title when it has one")
    func failureNotice() {
        let named = ProjectImportPipeline.failureNotice(fileName: "Locked.pdf", message: "reason")
        #expect(named.title.contains("Locked.pdf"))
        #expect(named.message == "reason")

        let general = ProjectImportPipeline.failureNotice(fileName: nil, message: "reason")
        #expect(!general.title.isEmpty)
        #expect(general.message == "reason")
    }

    // MARK: Preparing files for OCR

    @Test("Images and PDF pages come out in filename order, as one list")
    func prepareOrdersByFilename() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        // Picked in an order that is neither alphabetical nor grouped by type.
        let urls = [
            try ImportFixtures.file("03 back.jpg", in: directory),
            try ImportFixtures.pdf("02 middle.pdf", pageCount: 2, in: directory),
            try ImportFixtures.file("01 front.jpg", in: directory),
            try ImportFixtures.pdf("04 appendix.pdf", pageCount: 1, in: directory),
        ]

        var estimate = 0
        let prepared = try await ProjectImportPipeline.shared.prepare(urls: urls) { estimate = $0 }

        #expect(estimate == 5)
        #expect(prepared.failures.isEmpty)
        // A PDF's pages are named "Page N"; they sit where the PDF's own name sorts.
        #expect(prepared.images.map(\.fileName) == ["01 front.jpg", "Page 1", "Page 2", "03 back.jpg", "Page 1"])
    }

    @Test("A folder's contents are ordered the same way, and the folder names the project")
    func prepareWalksFolders() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        let folder = try ImportFixtures.folder("Field Notes", in: directory)
        try ImportFixtures.file("page 10.jpg", in: folder)
        try ImportFixtures.pdf("page 9.pdf", pageCount: 1, in: folder)
        try ImportFixtures.file("page 2.jpg", in: folder)
        try ImportFixtures.file("readme.txt", in: folder)

        let prepared = try await ProjectImportPipeline.shared.prepare(urls: [folder])

        #expect(prepared.suggestedName == "Field Notes")
        // The stray text file is skipped without comment.
        #expect(prepared.images.map(\.fileName) == ["page 2.jpg", "Page 1", "page 10.jpg"])
        #expect(prepared.failures.isEmpty)
    }

    @Test("Tolerating failures: an unreadable PDF is reported and the rest is kept")
    func prepareToleratesUnreadablePDF() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        let urls = [
            try ImportFixtures.file("a.jpg", in: directory),
            try ImportFixtures.file("b broken.pdf", contents: Data("not a pdf".utf8), in: directory),
            try ImportFixtures.pdf("c.pdf", pageCount: 1, in: directory),
        ]

        let prepared = try await ProjectImportPipeline.shared.prepare(urls: urls, toleratingFailures: true)

        #expect(prepared.images.map(\.fileName) == ["a.jpg", "Page 1"])
        #expect(prepared.failures.map(\.fileName) == ["b broken.pdf"])
        #expect(prepared.failures.first?.message == PDFImportError.cannotLoad.localizedDescription)
    }

    @Test("Without tolerance, an unreadable PDF fails the whole call with its own error")
    func prepareThrowsByDefault() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        let broken = try ImportFixtures.file("broken.pdf", contents: Data("not a pdf".utf8), in: directory)

        await #expect(throws: PDFImportError.self) {
            try await ProjectImportPipeline.shared.prepare(urls: [broken])
        }
    }

    // MARK: Photos

    @Test("Picked photos become pages oldest first, whatever order the picker returned them in")
    func photosGoInCaptureOrder() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // Newest first, as the Mac's picker hands them over.
        let picked: [(fileName: String, captureDate: Date?)] = [
            ("IMG_0003.HEIC", start.addingTimeInterval(20)),
            ("IMG_0002.HEIC", start.addingTimeInterval(10)),
            ("IMG_0001.HEIC", start),
        ]
        #expect(ProjectImportPipeline.photoPageOrder(picked) == [2, 1, 0])

        // The date decides over the name (a camera's counter wraps at 9999).
        let wrapped: [(fileName: String, captureDate: Date?)] = [
            ("IMG_0001.HEIC", start.addingTimeInterval(5)),
            ("IMG_9999.HEIC", start),
        ]
        #expect(ProjectImportPipeline.photoPageOrder(wrapped) == [1, 0])

        // Taken in the same instant: the name decides.
        let burst: [(fileName: String, captureDate: Date?)] = [("IMG_0011.JPG", start), ("IMG_0010.JPG", start)]
        #expect(ProjectImportPipeline.photoPageOrder(burst) == [1, 0])
    }

    @Test("When any photo has no capture date, file names order them all")
    func undatedPhotosGoByName() {
        let photos: [(fileName: String, captureDate: Date?)] = [
            ("IMG_0010.PNG", nil),
            ("IMG_0002.JPG", Date(timeIntervalSince1970: 1_900_000_000)),
            ("IMG_0009.JPG", Date(timeIntervalSince1970: 1_800_000_000)),
        ]
        // Natural order: 2, 9, 10.
        #expect(ProjectImportPipeline.photoPageOrder(photos) == [1, 2, 0])
        // Same name everywhere (the "Photo N" fallback aside): the picker's order stands.
        #expect(ProjectImportPipeline.photoPageOrder([("a", nil), ("a", nil)]) == [0, 1])
    }

    @Test("A photo's capture date is read from its EXIF, sub-seconds and UTC offset included")
    func captureDateFromEXIF() throws {
        let image = Fixtures.scanImage(width: 40, height: 40, columns: [])
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:12:05 19:35:44",
                kCGImagePropertyExifSubsecTimeOriginal: "25",
                kCGImagePropertyExifOffsetTimeOriginal: "-08:00",
            ]
        ] as CFDictionary)
        CGImageDestinationFinalize(destination)

        let date = try #require(PlatformImage.captureDate(of: output as Data))
        // 2026-12-06 03:35:44.25 UTC
        #expect(abs(date.timeIntervalSince1970 - 1_796_528_144.25) < 0.001)

        // No metadata, no date.
        #expect(PlatformImage.captureDate(of: Fixtures.jpegData(image)) == nil)
    }
}

/// The queue itself, end to end: real files, real rendering and recognition, the hosted app's in-memory store. One test, because the queue and its notices are process-wide state.
@Suite("Import queue")
struct ImportQueueTests {

    @Test("Several PDFs become several projects, a folder becomes one, and what can't be read is reported without stopping the rest")
    func importDividesContinuesAndReports() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        // Names no other test (or project) uses, so this test can find exactly what it made.
        let tag = UUID().uuidString.prefix(8)
        let folderName = "Receipts \(tag)"
        let folder = try ImportFixtures.folder(folderName, in: directory)
        let scan = Fixtures.jpegData(Fixtures.scanImage(width: 850, height: 1100, columns: [(x: 0.1, width: 0.8, heading: "RECEIPT")]))
        try ImportFixtures.file("receipt 2.jpg", contents: scan, in: folder)
        try ImportFixtures.file("receipt 1.jpg", contents: scan, in: folder)

        let urls = [
            try ImportFixtures.pdf("Lease \(tag).pdf", pageCount: 2, in: directory),
            try ImportFixtures.file("Slides \(tag).pptx", in: directory),
            folder,
            try ImportFixtures.file("Broken \(tag).pdf", contents: Data("not a pdf".utf8), in: directory),
            try ImportFixtures.pdf("Bylaws \(tag).pdf", pageCount: 1, in: directory),
        ]

        let pipeline = ProjectImportPipeline.shared
        let context = AppModelContainer.shared.mainContext
        func projects() throws -> [Document] {
            try context.fetch(FetchDescriptor<Document>())
                .filter { $0.name.hasSuffix(String(tag)) }
                .sorted { $0.createdAt < $1.createdAt }
        }
        func notices() -> [ProjectImportPipeline.ImportNotice] {
            pipeline.notices.filter { ($0.title + $0.message).contains(tag) }
        }

        await pipeline.importProjects(from: urls)

        let made = try projects()
        defer {
            // Leave the hosted app as it was found.
            for document in made { context.delete(document) }
            try? context.save()
            for notice in pipeline.notices { pipeline.acknowledge(notice) }
        }

        // The folder's project first, then each PDF in filename order — the broken one made nothing.
        #expect(made.map(\.name) == [folderName, "Bylaws \(tag)", "Lease \(tag)"])
        #expect(pipeline.pendingProjects.isEmpty)

        // Inside the folder's project, pages follow the filenames.
        if let receipts = made.first {
            let names = Fixtures.sortedPages(of: receipts).compactMap(\.originalFileName)
            #expect(names.first?.hasPrefix("receipt 1") == true)
            #expect(names.last?.hasPrefix("receipt 2") == true)
        }
        if made.count == 3 {
            #expect(made[1].totalPages == 1)
            #expect(made[2].totalPages == 2)
            // Named by a person, so the on-device model is not asked for a title.
            #expect(made.allSatisfy { !$0.isAutoTitled })
        }

        // Both problems were reported: the unsupported file, and the PDF that wouldn't open (named in its title).
        let reported = notices()
        #expect(reported.count == 2)
        #expect(reported.contains { $0.message.contains("Slides \(tag).pptx") })
        #expect(reported.contains { $0.title.contains("Broken \(tag).pdf") && $0.message == PDFImportError.cannotLoad.localizedDescription })
    }
}

/// The two shapes a drop's item providers come in (see `DroppedFiles`).
@Suite("Dropped files")
struct DroppedFilesTests {

    @Test("Every provider with a file URL is loaded, in order, and used where it is")
    func loadsEveryFileURL() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        let urls = [
            try ImportFixtures.file("b.pdf", in: directory),
            try ImportFixtures.file("a.pdf", in: directory),
            try ImportFixtures.file("Slides.pptx", in: directory),
        ]
        let providers = urls.map { NSItemProvider(object: $0 as NSURL) }

        let loaded = await DroppedFiles.load(from: providers)

        // All three — an unsupported file included, so the import can say so.
        #expect(loaded.urls.map(\.standardizedFileURL) == urls.map(\.standardizedFileURL))
        #expect(loaded.temporaryDirectory == nil)
    }

    @Test("A provider that carries contents but no URL is copied, and the copy is removed afterwards")
    func copiesContentOnlyProviders() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        let source = try ImportFixtures.pdf("Dragged.pdf", pageCount: 1, in: directory)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(for: .pdf, visibility: .all) { completion in
            completion(source, false, nil)
            return nil
        }
        // Something MultiScan has no use for: skipped, not an error.
        let text = NSItemProvider(object: "just some text" as NSString)

        let loaded = await DroppedFiles.load(from: [text, provider])

        let copy = try #require(loaded.urls.first)
        #expect(loaded.urls.count == 1)
        #expect(copy.pathExtension == "pdf")
        #expect(copy.standardizedFileURL != source.standardizedFileURL)
        #expect(try Data(contentsOf: copy) == Data(contentsOf: source))

        let staging = try #require(loaded.temporaryDirectory)
        loaded.cleanUp()
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        // The original is untouched.
        #expect(FileManager.default.fileExists(atPath: source.path))
    }
}

/// Files on disk for the import tests. Types come from the extension, so most files need no real contents.
private enum ImportFixtures {
    static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "ImportPlanTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    @discardableResult
    static func folder(_ name: String, in directory: URL) throws -> URL {
        let url = directory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    static func file(_ name: String, contents: Data = Data([0]), in directory: URL) throws -> URL {
        let url = directory.appending(path: name)
        try contents.write(to: url)
        return url
    }

    /// A real PDF with `pageCount` small blank pages (small, so rendering at 300 DPI stays quick).
    @discardableResult
    static func pdf(_ name: String, pageCount: Int, in directory: URL) throws -> URL {
        let url = directory.appending(path: name)
        var box = CGRect(x: 0, y: 0, width: 72, height: 96)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for _ in 0..<pageCount {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(gray: 0.5, alpha: 1))
            context.fill(CGRect(x: 10, y: 10, width: 20, height: 20))
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }
}
