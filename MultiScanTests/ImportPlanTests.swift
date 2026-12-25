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

    @Test("Files that shared a name keep their order")
    func prepareKeepsTheOrderOfFilesThatSharedAName() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        // What files of one name are called once they are in a folder together (`SharedImportInbox.uniqueFileName`).
        let names = ["image.jpg", "image 2.jpg", "image 3.jpg", "image 10.jpg"]
        let urls = try names.map { try ImportFixtures.file($0, in: directory) }
        let prepared = try await ProjectImportPipeline.shared.prepare(urls: urls)
        #expect(prepared.images.map(\.fileName) == names)

        // Photos without a capture date go by their names, too, and so do PDFs.
        let photos = names.reversed().map { (fileName: $0, captureDate: Date?.none) }
        #expect(ProjectImportPipeline.photoPageOrder(photos) == [3, 2, 1, 0])
        let pdfs = ["Scan 2.pdf", "Scan.pdf"].map { directory.appending(path: $0) }
        #expect(await ProjectImportPipeline.plan(for: pdfs).pdfs.map(\.lastPathComponent) == ["Scan.pdf", "Scan 2.pdf"])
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

    @Test("Folders stay whole: one after another, and by filename within each")
    func prepareKeepsFoldersTogether() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        func chapter(_ name: String, _ prefix: String, in parent: URL) throws -> URL {
            let folder = try ImportFixtures.folder(name, in: parent)
            for number in 1...2 { try ImportFixtures.file("00\(number)\(prefix).jpg", in: folder) }
            return folder
        }
        let book = try ImportFixtures.folder("Book", in: directory)
        let tenth = try chapter("Chapter 10", "c", in: book)
        let second = try chapter("Chapter 2", "b", in: book)
        _ = try chapter("Notes", "n", in: second)

        // Nested in one picked folder.
        let whole = try await ProjectImportPipeline.shared.prepare(urls: [book])
        #expect(whole.images.map(\.fileName) == ["001b.jpg", "002b.jpg", "001n.jpg", "002n.jpg", "001c.jpg", "002c.jpg"])

        // Picked side by side, with a file between them.
        let cover = try ImportFixtures.file("Chapter 5.jpg", in: directory)
        let sideBySide = try await ProjectImportPipeline.shared.prepare(urls: [tenth, cover, second])
        #expect(sideBySide.images.map(\.fileName) == ["001b.jpg", "002b.jpg", "001n.jpg", "002n.jpg", "Chapter 5.jpg", "001c.jpg", "002c.jpg"])

        // Two folders of the same name aren't mixed either.
        let one = try chapter("Scans", "x", in: try ImportFixtures.folder("First", in: directory))
        let other = try chapter("Scans", "y", in: try ImportFixtures.folder("Second", in: directory))
        let sameName = try await ProjectImportPipeline.shared.prepare(urls: [other, one])
        #expect(sameName.images.map(\.fileName) == ["001y.jpg", "002y.jpg", "001x.jpg", "002x.jpg"])

        // What follows a period in a folder's name is no extension.
        let year = try ImportFixtures.folder("Year", in: directory)
        _ = try chapter("2024.02", "f", in: year)
        _ = try chapter("2024.01", "j", in: year)
        _ = try chapter("2024 Index", "i", in: year)
        let dated = try await ProjectImportPipeline.shared.prepare(urls: [year])
        #expect(dated.images.map(\.fileName) == ["001i.jpg", "002i.jpg", "001j.jpg", "002j.jpg", "001f.jpg", "002f.jpg"])
    }

    // MARK: Chapters from folders

    /// What `prepare` makes of `urls`: each page's file name, behind the title of the chapter it opens, if any.
    private func outline(_ urls: [URL]) async throws -> [String] {
        try await ProjectImportPipeline.shared.prepare(urls: urls, toleratingFailures: true).images.map { scan in
            (scan.chapterTitle.map { "[\($0)] " } ?? "") + scan.fileName
        }
    }

    @Test("Each subfolder is a chapter, whatever its files are")
    func subfoldersBecomeChapters() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let book = try ImportFixtures.folder("Book", in: directory)
        try ImportFixtures.file("Appendix.jpg", in: book)
        let tenth = try ImportFixtures.folder("Chapter 10", in: book)
        try ImportFixtures.file("1.jpg", contents: ImportFixtures.tiff([(CGSize(width: 40, height: 60), 1), (CGSize(width: 40, height: 60), 1)]), in: tenth)
        let second = try ImportFixtures.folder("Chapter 2", in: book)
        try ImportFixtures.pdf("1.pdf", pageCount: 2, in: second)
        try ImportFixtures.file("2.jpg", in: second)
        // Nothing to import in these, and so no chapters.
        _ = try ImportFixtures.folder("Chapter 3", in: book)
        try ImportFixtures.file("notes.txt", in: try ImportFixtures.folder("Chapter 4", in: book))

        let pages = try await outline([book])
        #expect(pages.count == 6)
        #expect(Array(pages.prefix(4)) == ["Appendix.jpg", "[Chapter 2] Page 1", "Page 2", "2.jpg"])
        // One file with two pages opens its chapter once.
        #expect(pages[4].hasPrefix("[Chapter 10] 1.jpg"))
        #expect(pages[5].hasPrefix("1.jpg"))

        // A folder without subfolders has no chapters.
        #expect(try await outline([second]) == ["Page 1", "Page 2", "2.jpg"])
    }

    @Test("Loose files behind a subfolder aren't taken into its chapter")
    func looseFilesAreNotInTheChapterBefore() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let book = try ImportFixtures.folder("Book", in: directory)
        try ImportFixtures.file("a.jpg", in: try ImportFixtures.folder("Body", in: book))
        try ImportFixtures.file("Cover.jpg", in: book)
        try ImportFixtures.file("Index.jpg", in: book)
        #expect(try await outline([book]) == ["[Body] a.jpg", "[Cover] Cover.jpg", "Index.jpg"])
    }

    @Test("A folder in a subfolder is named with the way to it")
    func nestedFoldersAreNamedWithTheirPath() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let book = try ImportFixtures.folder("Book", in: directory)
        for part in ["Part 1", "Part 2"] {
            let folder = try ImportFixtures.folder(part, in: book)
            try ImportFixtures.file("0.jpg", in: folder)
            try ImportFixtures.file("1.jpg", in: try ImportFixtures.folder("Scans", in: folder))
        }
        #expect(try await outline([book]) == ["[Part 1] 0.jpg", "[Part 1 — Scans] 1.jpg", "[Part 2] 0.jpg", "[Part 2 — Scans] 1.jpg"])
    }

    @Test("Folders picked side by side are chapters too, also when they have the same name; files picked by themselves aren't")
    func pickedFoldersBecomeChapters() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let folders = try ["First", "Second"].map { parent in
            let folder = try ImportFixtures.folder("Scans", in: try ImportFixtures.folder(parent, in: directory))
            try ImportFixtures.file("\(parent).jpg", in: folder)
            return folder
        }
        #expect(try await outline(folders) == ["[Scans] First.jpg", "[Scans] Second.jpg"])

        let files = try ["1.jpg", "2.jpg"].map { try ImportFixtures.file($0, in: directory) }
        #expect(try await outline(files) == ["1.jpg", "2.jpg"])
    }

    @Test("A file that can't be read costs its chapter neither the title nor its place")
    func anUnreadableFileKeepsTheChapter() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let book = try ImportFixtures.folder("Book", in: directory)
        let broken = Data("not a pdf".utf8)
        // The first file of its chapter.
        let one = try ImportFixtures.folder("One", in: book)
        try ImportFixtures.file("1.pdf", contents: broken, in: one)
        try ImportFixtures.file("2.jpg", in: one)
        // All there is of a chapter, in the middle of the one it is in.
        let two = try ImportFixtures.folder("Two", in: book)
        try ImportFixtures.file("1.jpg", in: two)
        try ImportFixtures.file("1.pdf", contents: broken, in: try ImportFixtures.folder("2", in: two))
        try ImportFixtures.file("3.jpg", in: two)
        #expect(try await outline([book]) == ["[One] 2.jpg", "[Two] 1.jpg", "3.jpg"])
    }

    // MARK: Files that can't be read

    @Test("Scans that are gone or can't be read are reported, in one notice")
    func prepareReportsWhatItCannotRead() async throws {
        let directory = try ImportFixtures.directory()
        let folder = try ImportFixtures.folder("Scans", in: directory)
        let locked = try ImportFixtures.file("b.jpg", in: folder)
        let closed = try ImportFixtures.folder("Closed", in: folder)
        let permissions = { (url: URL, mode: Int) in try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
        defer {
            try? permissions(closed, 0o700)
            ImportFixtures.remove(directory)
        }
        try ImportFixtures.file("a.jpg", in: folder)
        try ImportFixtures.file("c.jpg", in: closed)
        try ImportFixtures.file("readme.txt", in: folder)
        try permissions(locked, 0)
        try permissions(closed, 0)
        let gone = directory.appending(path: "gone.jpg")

        let prepared = try await ProjectImportPipeline.shared.prepare(urls: [folder, gone], toleratingFailures: true)
        #expect(prepared.images.map(\.fileName) == ["a.jpg"])
        #expect(Set(prepared.failures.map(\.fileName)) == ["b.jpg", "Closed", "gone.jpg"])

        // One alert for the three of them, however many there are.
        let notices = ProjectImportPipeline.notices(for: prepared.failures)
        #expect(notices.count == 1)
        #expect(notices.first?.message.contains("gone.jpg") == true)
        // A single one is named in the title, and a failure of another kind has its own alert.
        let single = ProjectImportPipeline.ImportFailure.unreadable("gone.jpg")
        let password = ProjectImportPipeline.ImportFailure(fileName: "locked.pdf", message: "Password-protected")
        #expect(ProjectImportPipeline.notices(for: [single, password]).map(\.title.isEmpty) == [false, false])
        #expect(ProjectImportPipeline.notices(for: [single]).first?.title.contains("gone.jpg") == true)

        // A caller with one input gets the error.
        await #expect(throws: ProjectImportPipeline.ImportError.self) {
            try await ProjectImportPipeline.shared.prepare(urls: [directory.appending(path: "gone.pdf")])
        }
    }

    @Test("A PDF that is gone when its turn comes is reported by name")
    func aVanishedPDFIsReported() async throws {
        let name = "Vanished \(UUID().uuidString.prefix(8)).pdf"
        let pipeline = ProjectImportPipeline()
        await pipeline.importProjects(from: [FileManager.default.temporaryDirectory.appending(path: name)])
        #expect(pipeline.notices.count == 1)
        #expect(pipeline.notices.first?.title.contains(name) == true)
        #expect(pipeline.pendingProjects.isEmpty)
    }

    @Test("Photos that couldn't be loaded are counted")
    func missingPhotosAreCounted() {
        #expect(ProjectImportPipeline.missingPhotosFailure(count: 0) == nil)
        #expect(ProjectImportPipeline.missingPhotosFailure(count: 3)?.message.contains("3") == true)
    }

    // MARK: Files with several pages

    @Test("Each page of a TIFF becomes a page, upright as it was; a preview doesn't")
    func aTIFFIsTakenApart() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }

        let tiff = try ImportFixtures.tiff([
            (size: CGSize(width: 850, height: 1100), orientation: 1),
            (size: CGSize(width: 170, height: 220), orientation: 1),
            (size: CGSize(width: 1100, height: 850), orientation: 6),
            (size: CGSize(width: 860, height: 1100), orientation: 1),
        ])
        let urls = [
            try ImportFixtures.file("3 back.jpg", in: directory),
            try ImportFixtures.file("2 fax.tiff", contents: tiff, in: directory),
            try ImportFixtures.file("1 front.jpg", in: directory),
        ]
        var estimate = 0
        let prepared = try await ProjectImportPipeline.shared.prepare(urls: urls) { estimate = $0 }

        #expect(estimate == 5)
        #expect(prepared.failures.isEmpty)
        let names = prepared.images.map(\.fileName)
        #expect(names.first == "1 front.jpg")
        #expect(names.last == "3 back.jpg")
        #expect(names.dropFirst().dropLast().allSatisfy { $0.hasPrefix("2 fax.tiff") })
        #expect(Set(names).count == 5)

        // In order, one image each, orientation and resolution kept.
        let pages = try prepared.images.dropFirst().dropLast().map { image in
            let source = try #require(CGImageSourceCreateWithData(image.data as CFData, nil))
            #expect(CGImageSourceGetCount(source) == 1)
            return try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        }
        #expect(pages.map { $0[kCGImagePropertyPixelWidth] as? Int } == [850, 1100, 860])
        #expect(pages.map { $0[kCGImagePropertyOrientation] as? Int } == [1, 6, 1])
        #expect(pages.map { $0[kCGImagePropertyDPIWidth] as? Int } == [200, 200, 200])

        // One that is stored whole is left that way: re-encoded, it would be its first page.
        #expect(PlatformImage.heicReencoding(tiff) == nil)
        let page = try #require(prepared.images.dropFirst().first)
        #expect(PlatformImage.heicReencoding(page.data) != nil)
    }

    @Test func onlyASmallCopyOfThePageBeforeItIsAPreview() {
        let letter = CGSize(width: 1700, height: 2200)
        #expect(MultiPageTIFF.isPreview(CGSize(width: 170, height: 220), of: letter))
        // Half-size, but big enough to read: a smaller sheet.
        #expect(!MultiPageTIFF.isPreview(CGSize(width: 850, height: 1100), of: letter))
        // Another shape: a receipt.
        #expect(!MultiPageTIFF.isPreview(CGSize(width: 200, height: 500), of: letter))
        #expect(!MultiPageTIFF.isPreview(letter, of: letter))
        #expect(!MultiPageTIFF.isPreview(.zero, of: letter))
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

/// The queue itself, end to end: real files, real rendering and recognition, the hosted app's in-memory store. A pipeline of its own, because other suites have imports waiting in the app's.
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

        let pipeline = ProjectImportPipeline()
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
        }

        // Both problems were reported: the unsupported file, and the PDF that wouldn't open (named in its title).
        let reported = notices()
        #expect(reported.count == 2)
        #expect(reported.contains { $0.message.contains("Slides \(tag).pptx") })
        #expect(reported.contains { $0.title.contains("Broken \(tag).pdf") && $0.message == PDFImportError.cannotLoad.localizedDescription })
    }

    @Test("Subfolders are chapters in the project, and in one they are added to, unless its own pages would end up in them", .timeLimit(.minutes(2)))
    func subfoldersBecomeChapterMarks() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let tag = String(UUID().uuidString.prefix(8))
        let scan = Fixtures.jpegData(Fixtures.scanImage(width: 120, height: 160, columns: []))
        func book(_ name: String, chapters: [String]) throws -> URL {
            let book = try ImportFixtures.folder(name, in: directory)
            for chapter in chapters {
                let folder = try ImportFixtures.folder(chapter, in: book)
                for number in 1...2 { try ImportFixtures.file("\(number).jpg", contents: scan, in: folder) }
            }
            return book
        }
        func titles(_ document: Document) -> [String?] { Fixtures.sortedPages(of: document).map { $0.chapterMark?.title } }

        let pipeline = ProjectImportPipeline()
        await pipeline.importProjects(from: [try book("Book \(tag)", chapters: ["A", "B"])])
        let made = try projects(tagged: tag)
        defer { delete(made) }
        let document = try #require(made.first)
        #expect(titles(document) == ["A", nil, "B", nil])
        // The user's own words, not a guess of the app's.
        #expect(Fixtures.sortedPages(of: document).allSatisfy { !$0.sectionTitleIsAutomatic })

        let more = try book("More", chapters: ["C", "D"])
        func add(after number: Int?) async throws {
            let anchor = number.map { number in PageInsertion(.after, Fixtures.sortedPages(of: document)[number - 1]) }
            try await pipeline.addPages(to: document, insertion: anchor, engine: EngineChoice(configuration: .default)) {
                try await pipeline.prepare(urls: [more])
            }
        }
        // On the end.
        try await add(after: nil)
        #expect(titles(document) == ["A", nil, "B", nil, "C", nil, "D", nil])
        // Between two chapters.
        try await add(after: 2)
        #expect(titles(document) == ["A", nil, "C", nil, "D", nil, "B", nil, "C", nil, "D", nil])
        // In the middle of A, whose second page would be in D.
        try await add(after: 1)
        #expect(titles(document) == ["A", nil, nil, nil, nil, nil, "C", nil, "D", nil, "B", nil, "C", nil, "D", nil])
    }

    // MARK: Files that go away while their import waits

    /// Queues `urls` behind an import that doesn't end, deletes them, and lets the queue go on.
    private func importDeleting(_ urls: [URL], holding: @escaping ([URL]) -> QueuedFiles) async throws -> ProjectImportPipeline {
        var held: [QueuedFiles] = []
        let pipeline = ProjectImportPipeline(holdFiles: { urls in
            let files = holding(urls)
            held.append(files)
            return files
        })
        let (hold, release) = AsyncStream<Never>.makeStream()
        let first = Task {
            try await pipeline.importQueuedProject(engine: EngineChoice(configuration: .default)) {
                for await _ in hold {}
                return nil
            }
        }
        while pipeline.pendingProjects.isEmpty { await Task.yield() }
        let importing = Task { await pipeline.importProjects(from: urls) }
        while pipeline.pendingProjects.count < 2 { await Task.yield() }
        for files in held { _ = await files.urls() }
        for url in urls { try FileManager.default.removeItem(at: url) }
        release.finish()
        _ = try await first.value
        await importing.value
        return pipeline
    }

    @Test("Files deleted while their import waits are imported all the same", .timeLimit(.minutes(2)))
    func deletedFilesAreImported() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let tag = String(UUID().uuidString.prefix(8))
        let folder = try ImportFixtures.folder("Book \(tag)", in: directory)
        let scan = Fixtures.jpegData(Fixtures.scanImage(width: 120, height: 160, columns: []))
        try ImportFixtures.file("1.jpg", contents: scan, in: try ImportFixtures.folder("One", in: folder))
        let pdf = try ImportFixtures.pdf("Lease \(tag).pdf", pageCount: 2, in: directory)

        let pipeline = try await importDeleting([folder, pdf]) { QueuedFiles($0) }
        let made = try projects(tagged: tag)
        defer { delete(made) }
        #expect(made.map(\.name) == ["Book \(tag)", "Lease \(tag)"])
        #expect(made.map(\.totalPages) == [1, 2])
        #expect(made.first.map { Fixtures.sortedPages(of: $0).map(\.sectionTitle) } == ["One"])
        #expect(pipeline.notices.isEmpty)
    }

    @Test("Deleted files that were too large to hold are passed over without a word", .timeLimit(.minutes(2)))
    func deletedLargeFilesArePassedOver() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let tag = String(UUID().uuidString.prefix(8))
        let folder = try ImportFixtures.folder("Book \(tag)", in: directory)
        try ImportFixtures.file("1.jpg", in: folder)
        let pdf = try ImportFixtures.pdf("Lease \(tag).pdf", pageCount: 1, in: directory)

        let copies = CountedCopies(limit: 0)
        let pipeline = try await importDeleting([folder, pdf]) { QueuedFiles($0, copies: copies, clones: false) }
        #expect(try projects(tagged: tag).isEmpty)
        #expect(pipeline.notices.isEmpty)
        #expect(pipeline.pendingProjects.isEmpty)
    }

    // MARK: Cancelling

    private func projects(tagged tag: String) throws -> [Document] {
        try AppModelContainer.shared.mainContext.fetch(FetchDescriptor<Document>())
            .filter { $0.name.hasSuffix(tag) }
            .sorted { $0.createdAt < $1.createdAt }
    }

    private func delete(_ documents: [Document]) {
        let context = AppModelContainer.shared.mainContext
        for document in documents { context.delete(document) }
        try? context.save()
    }

    @Test("An import cancelled while it waits leaves nothing, and those behind it go on in order", .timeLimit(.minutes(2)))
    func cancelsAWaitingImport() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let tag = String(UUID().uuidString.prefix(8))
        let urls = try ["A", "B", "C"].map { try ImportFixtures.pdf("\($0) \(tag).pdf", pageCount: 1, in: directory) }

        // Something shared is being read, and holds the queue up.
        var held: [QueuedFiles] = []
        let pipeline = ProjectImportPipeline(holdFiles: { urls in
            let files = QueuedFiles(urls)
            held.append(files)
            return files
        })
        let (hold, release) = AsyncStream<Never>.makeStream()
        let shared = Task {
            try await pipeline.importQueuedProject(engine: EngineChoice(configuration: .default)) {
                for await _ in hold {}
                return nil
            }
        }
        while pipeline.pendingProjects.isEmpty { await Task.yield() }
        let importing = Task { await pipeline.importProjects(from: urls) }
        while pipeline.pendingProjects.count < 4 { await Task.yield() }

        // That isn't Home's to cancel.
        let first = try #require(pipeline.pendingProjects.first)
        #expect(!first.canBeCancelled)
        #expect(!pipeline.cancelPending(first.id))

        let a = try #require(pipeline.pendingProjects.first { $0.name == "A \(tag)" })
        let b = try #require(pipeline.pendingProjects.first { $0.name == "B \(tag)" })
        #expect(b.canBeCancelled)
        let copy = try #require(await held.first { $0.originals == [urls[1]] }?.urls().first)
        #expect(copy != urls[1])
        #expect(FileManager.default.fileExists(atPath: copy.path))
        #expect(pipeline.cancelPending(b.id))
        // Its card goes at once, and not when its turn would have come.
        #expect(pipeline.pendingProjects.map(\.name) == [nil, "A \(tag)", "C \(tag)"])
        #expect(!pipeline.cancelPending(b.id))
        // Nor is its file kept any longer. (Deleted off the main actor: this ends at the time limit if it isn't.)
        while FileManager.default.fileExists(atPath: copy.path) { try await Task.sleep(for: .milliseconds(10)) }

        release.finish()
        #expect(try await shared.value == nil)
        await importing.value

        let made = try projects(tagged: tag)
        defer { delete(made) }
        #expect(made.map(\.name) == ["A \(tag)", "C \(tag)"])
        #expect(pipeline.pendingProjects.isEmpty)
        #expect(pipeline.notices.isEmpty)

        // A menu that was opened on the placeholder and is still there does nothing to the project.
        #expect(!pipeline.cancelPending(a.id))
        #expect(try projects(tagged: tag).count == 2)
    }

    @Test("An import cancelled while its files are read makes no project and says nothing", .timeLimit(.minutes(2)))
    func cancelsAnImportThatIsBeingPrepared() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let tag = String(UUID().uuidString.prefix(8))
        let urls = [
            try ImportFixtures.pdf("A \(tag).pdf", pageCount: 600, in: directory),
            try ImportFixtures.pdf("B \(tag).pdf", pageCount: 1, in: directory),
        ]

        let pipeline = ProjectImportPipeline()
        let rendered = PDFImportService.renderedPageCount
        let importing = Task { await pipeline.importProjects(from: urls) }
        while pipeline.pendingProjects.isEmpty || PDFImportService.renderedPageCount == rendered { await Task.yield() }

        let a = try #require(pipeline.pendingProjects.first)
        #expect(a.name == "A \(tag)")
        #expect(pipeline.cancelPending(a.id))
        #expect(pipeline.pendingProjects.map(\.name) == ["B \(tag)"])
        await importing.value

        let made = try projects(tagged: tag)
        defer { delete(made) }
        #expect(made.map(\.name) == ["B \(tag)"])
        #expect(pipeline.pendingProjects.isEmpty)
        #expect(pipeline.notices.isEmpty)
    }
}

/// The copies an import reads when its turn comes (QueuedFiles.swift).
@Suite("Files of waiting imports")
struct QueuedFilesTests {

    private func isThere(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// `release` returns before the copies are gone.
    private func waitUntilGone(_ url: URL) async throws {
        while isThere(url) { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("Copies keep their names and their order, and go when they are released", .timeLimit(.minutes(1)))
    func copiesStandInForTheFiles() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let folders = try ["A", "B"].map { parent in
            let folder = try ImportFixtures.folder("Scans", in: try ImportFixtures.folder(parent, in: directory))
            try ImportFixtures.file("\(parent).jpg", in: folder)
            return folder
        }
        // The link goes on working when what it leads to is deleted.
        let target = try ImportFixtures.file("target.jpg", contents: Data([7]), in: directory)
        let link = directory.appending(path: "link.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let files = QueuedFiles(folders + [link])
        let urls = await files.urls()
        try FileManager.default.removeItem(at: target)
        for folder in folders { try FileManager.default.removeItem(at: folder) }
        #expect(urls.map(\.lastPathComponent) == ["Scans", "Scans", "link.jpg"])
        #expect(isThere(urls[0].appending(path: "A.jpg")))
        #expect(isThere(urls[1].appending(path: "B.jpg")))
        #expect(try Data(contentsOf: urls[2]) == Data([7]))

        files.release()
        for url in urls { try await waitUntilGone(url) }
    }

    @Test("What is too large is read where it is, and left out once it is gone; what was never there is still asked for")
    func largeFilesStayWhereTheyAre() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let kept = try ImportFixtures.file("kept.jpg", contents: Data(count: 200), in: directory)
        let deleted = try ImportFixtures.file("deleted.jpg", contents: Data(count: 200), in: directory)
        let small = try ImportFixtures.file("small.jpg", contents: Data(count: 100), in: directory)
        let missing = directory.appending(path: "missing.jpg")

        let files = QueuedFiles([kept, deleted, small, missing], copies: CountedCopies(limit: 150), clones: false)
        defer { files.release() }
        _ = await files.urls()
        try FileManager.default.removeItem(at: deleted)
        try FileManager.default.removeItem(at: small)
        let urls = await files.urls()
        #expect(urls.map(\.lastPathComponent) == ["kept.jpg", "small.jpg", "missing.jpg"])
        #expect(urls.first == kept)
        #expect(urls.last == missing)
        #expect(isThere(urls[1]))
    }

    @Test("The limit is for the whole queue, and what is released makes room again", .timeLimit(.minutes(1)))
    func theLimitIsShared() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        // What a folder holds counts, however deep.
        let folder = try ImportFixtures.folder("Scans", in: directory)
        try ImportFixtures.file("1.jpg", contents: Data(count: 60), in: try ImportFixtures.folder("One", in: folder))
        let file = try ImportFixtures.file("2.jpg", contents: Data(count: 60), in: directory)
        let copies = CountedCopies(limit: 100)

        let first = QueuedFiles([folder], copies: copies, clones: false)
        let copy = try #require(await first.urls().first)
        #expect(copy != folder)
        let second = QueuedFiles([file], copies: copies, clones: false)
        #expect(await second.urls() == [file])
        second.release()

        first.release()
        try await waitUntilGone(copy)
        // The count follows right after.
        var isCopied = false
        while !isCopied {
            let third = QueuedFiles([file], copies: copies, clones: false)
            isCopied = await third.urls() != [file]
            third.release()
        }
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

    @Test("Every item is asked for before the first has arrived", .timeLimit(.minutes(1)))
    func asksForEveryItemAtOnce() async throws {
        let directory = try ImportFixtures.directory()
        defer { ImportFixtures.remove(directory) }
        let sources = try (1...3).map { try ImportFixtures.file("\($0).pdf", in: directory) }

        // None is handed over until all three have been asked for. Asked one after another, the first would be waited for forever.
        let gate = Gate(opensAt: sources.count)
        let providers = sources.map { source in
            let provider = NSItemProvider()
            provider.registerFileRepresentation(for: .pdf, visibility: .all) { completion in
                gate.ask { completion(source, false, nil) }
                return nil
            }
            return provider
        }
        let loaded = await DroppedFiles.begin(loading: providers).finished()
        defer { loaded.cleanUp() }
        #expect(loaded.urls.map(\.lastPathComponent) == ["1.pdf", "2.pdf", "3.pdf"])
        #expect(loaded.failures.isEmpty)
    }

    /// Holds answers back until there are `limit` of them. The providers ask on queues of their own.
    private nonisolated final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var waiting: [() -> Void] = []

        init(opensAt limit: Int) { self.limit = limit }

        func ask(_ answer: @escaping () -> Void) {
            let ready = lock.withLock {
                waiting.append(answer)
                return waiting.count == limit ? waiting : []
            }
            for answer in ready { answer() }
        }
    }

    @Test("An item that can't be delivered is reported by its name; one MultiScan has no use for isn't")
    func reportsWhatCannotBeLoaded() async {
        func undeliverable(_ name: String?) -> NSItemProvider {
            let provider = NSItemProvider()
            provider.suggestedName = name
            provider.registerFileRepresentation(for: .jpeg, visibility: .all) { completion in
                completion(nil, false, URLError(.notConnectedToInternet))
                return nil
            }
            return provider
        }
        let loaded = await DroppedFiles.load(from: [undeliverable("IMG_1234"), NSItemProvider(object: "just some text" as NSString), undeliverable(nil)])
        defer { loaded.cleanUp() }

        #expect(loaded.urls.isEmpty)
        #expect(loaded.failures.count == 2)
        #expect(loaded.failures.first?.fileName == "IMG_1234")
        #expect(loaded.failures.last?.fileName.isEmpty == false)
        #expect(loaded.failures.allSatisfy { $0.isUnreadable })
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

    /// A TIFF with an image of each size, at 200 DPI.
    static func tiff(_ images: [(size: CGSize, orientation: Int)]) throws -> Data {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, images.count, nil) else { throw CocoaError(.fileWriteUnknown) }
        for image in images {
            CGImageDestinationAddImage(destination, Fixtures.scanImage(width: Int(image.size.width), height: Int(image.size.height), columns: []), [
                kCGImagePropertyOrientation: image.orientation,
                kCGImagePropertyDPIWidth: 200,
                kCGImagePropertyDPIHeight: 200
            ] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return output as Data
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
