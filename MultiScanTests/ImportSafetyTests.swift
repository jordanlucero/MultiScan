//
//  ImportSafetyTests.swift
//  MultiScanTests
//
//  The parts of an import that deal with what comes from outside the app: file names chosen by another app or a shortcut, a PDF that renders only in part, and where the scans of an import are held while it runs.
//

import Foundation
import Testing
import UniformTypeIdentifiers
@testable import MultiScan

@Suite("Import safety")
struct ImportSafetyTests {

    // MARK: File names from outside

    @Test func aNameFromOutsideCannotLeaveItsDirectory() {
        #expect(SharedImportInbox.safeFileName("../../Library/Preferences/evil.pdf") == "..-..-Library-Preferences-evil.pdf")
        #expect(SharedImportInbox.safeFileName("..") == "File")
        #expect(SharedImportInbox.safeFileName(".") == "File")
        #expect(SharedImportInbox.safeFileName("", fallback: "file-3") == "file-3")
        #expect(SharedImportInbox.safeFileName("/") == "-")
        for name in ["../../x.pdf", "a/b.jpg", "..", "/etc/passwd", "a\\b.png", "plain.heic"] {
            let safe = SharedImportInbox.safeFileName(name)
            #expect(SharedImportInbox.isSingleFileName(safe))
            let joined = URL(fileURLWithPath: "/inbox/files").appendingPathComponent(safe).standardizedFileURL
            #expect(joined.deletingLastPathComponent().path == "/inbox/files")
        }
    }

    @Test func anOrdinaryNameIsKeptAndATitleWithASlashStaysReadable() {
        #expect(SharedImportInbox.safeFileName("Scan 0001.pdf") == "Scan 0001.pdf")
        #expect(SharedImportInbox.safeFileName("A/B Test Results.pdf") == "A-B Test Results.pdf")
        #expect(SharedImportInbox.safeFileName("  notes\n.jpg ") == "notes.jpg")

        // A web page's title as a file name: shortened, extension intact.
        let long = String(repeating: "x", count: 400) + ".pdf"
        let safe = SharedImportInbox.safeFileName(long)
        #expect(safe.hasSuffix(".pdf"))
        #expect(safe.utf8.count < 255)
    }

    @Test func manifestEntriesMustBePlainFileNames() {
        #expect(SharedImportInbox.isSingleFileName("page 1.jpg"))
        #expect(!SharedImportInbox.isSingleFileName("../other-batch/files/page.jpg"))
        #expect(!SharedImportInbox.isSingleFileName("/etc/passwd"))
        #expect(!SharedImportInbox.isSingleFileName(".."))
        #expect(!SharedImportInbox.isSingleFileName(""))
    }

    @Test func filesThatShareANameEachGetTheirOwn() {
        var taken: [String] = []
        for _ in 0..<3 {
            taken.append(SharedImportInbox.uniqueFileName(for: "image.jpg", among: taken))
        }
        #expect(taken == ["image.jpg", "image 2.jpg", "image 3.jpg"])
        // Case doesn't make two names different on the volumes these land on.
        #expect(SharedImportInbox.uniqueFileName(for: "IMAGE.JPG", among: taken) == "IMAGE 4.JPG")
        #expect(SharedImportInbox.uniqueFileName(for: "scan", among: ["scan"]) == "scan 2")
    }

    @Test func filesThatShareANameStayInTheirOrder() {
        // Twelve pictures handed over under one name, in page order. The import sorts by name.
        var staged: [String] = []
        for _ in 0..<12 {
            staged.append(SharedImportInbox.uniqueFileName(for: "image.jpg", among: staged))
        }
        #expect(staged.shuffled().sorted { FileNameOrder.compare($0, $1) == .orderedAscending } == staged)

        // Everything else as before.
        let names = ["01 front.jpg", "page.jpg", "page.pdf", "page 2.jpg", "page 10.jpg", "Page 11.jpg"]
        #expect(names.reversed().sorted { FileNameOrder.compare($0, $1) == .orderedAscending } == names)
        #expect(FileNameOrder.compare("a.jpg", "a.jpg") == .orderedSame)
    }

    @Test func aPeriodInANameIsNotAnExtension() {
        #expect(SharedImportInbox.title(forFileNamed: "Invoice v1.2") == "Invoice v1.2")
        #expect(SharedImportInbox.title(forFileNamed: "3.5.2025") == "3.5.2025")
        #expect(SharedImportInbox.title(forFileNamed: "Invoice v1.2.pdf") == "Invoice v1.2")
        #expect(SharedImportInbox.title(forFileNamed: "A/B Test.HEIC") == "A/B Test")
        #expect(SharedImportInbox.title(forFileNamed: "Lease") == "Lease")

        #expect(SharedImportInbox.fileName("Invoice v1.2", ofType: .pdf) == "Invoice v1.2.pdf")
        #expect(SharedImportInbox.fileName("Scan", ofType: .pdf) == "Scan.pdf")
        #expect(SharedImportInbox.fileName("Scan.PDF", ofType: .pdf) == "Scan.PDF")
        #expect(SharedImportInbox.fileName("photo.jpg", ofType: .jpeg) == "photo.jpg")
        #expect(SharedImportInbox.fileName("Scan", ofType: nil) == "Scan")
    }

    // MARK: What the share sheet left out

    @Test func whatCouldNotBeSharedIsSaidOnceTheAppHasTheRest() {
        #expect(SharedImportCoordinator.failures(for: []).isEmpty)

        let failures = SharedImportCoordinator.failures(for: [
            .init(name: "Letter.docx"),
            .init(name: "IMG_0004.heic", reason: "It is still in iCloud."),
            .init(name: "Budget.xlsx"),
        ])
        // The kinds MultiScan can't read in one alert, worded as on Home; a file that failed in its own.
        let notices = failures.map(ProjectImportPipeline.notice(for:))
        let expected = ProjectImportPipeline.unsupportedFilesNotice(for: ["Letter.docx", "Budget.xlsx"])
        #expect(notices.count == 2)
        #expect(notices.first?.title == expected?.title)
        #expect(notices.first?.message == expected?.message)
        #expect(notices.last?.title.contains("IMG_0004.heic") == true)
        #expect(notices.last?.message == "It is still in iCloud.")
    }

    // MARK: A PDF that lost pages

    @Test func aPDFThatRenderedOnlyInPartIsReportedAsSuch() throws {
        #expect(ProjectImportPipeline.skippedPagesFailure(fileName: "book.pdf", pages: []) == nil)

        let failure = try #require(ProjectImportPipeline.skippedPagesFailure(fileName: "book.pdf", pages: [4, 9]))
        #expect(failure.isPartial)
        #expect(failure.message.contains("4, 9"))

        // Named plainly: the file *was* imported.
        let notice = ProjectImportPipeline.notice(for: failure)
        #expect(notice.title == "book.pdf")
        #expect(notice.message == failure.message)

        // A file that wasn't imported at all still gets the "couldn't import" alert.
        let whole = ProjectImportPipeline.ImportFailure(fileName: "locked.pdf", message: "Password-protected")
        #expect(ProjectImportPipeline.notice(for: whole).title.contains("locked.pdf"))
        #expect(ProjectImportPipeline.notice(for: whole).title != "locked.pdf")

        // A long list is cut short, and says by how much. Either way it is a sentence: several of these can follow one another.
        #expect(failure.message.hasSuffix("4, 9."))
        let many = try #require(ProjectImportPipeline.skippedPagesFailure(fileName: "book.pdf", pages: Array(1...40)))
        #expect(many.message.hasSuffix("11, 12 and 28 more."))
        #expect(!many.message.contains("13"))
    }

    // MARK: Where an import's scans live

    /// The scratch files in the temporary folder that hold `size` bytes. Other tests import at the same time and have files of their own there, so the tests below look only for theirs, by a size nothing else has.
    private func scratchFiles(ofSize size: Int) -> Set<String> {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory
        return Set(((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter {
            $0.hasPrefix("ImportScratch-") && (try? manager.attributesOfItem(atPath: folder.appending(path: $0).path))?[.size] as? Int == size
        })
    }

    @Test func scratchDataIsTheSameBytesAndOutlivesItsFile() throws {
        let bytes = Data((0..<1_000_031).map { UInt8(truncatingIfNeeded: $0 &* 31) })

        // Made in memory, moved out of it: identical, and nothing left in the temporary directory.
        let before = scratchFiles(ofSize: bytes.count)
        let spilled = ImportScratch.spilled(bytes)
        #expect(spilled == bytes)
        #expect(scratchFiles(ofSize: bytes.count).subtracting(before).isEmpty)

        // Something small isn't worth a file and comes back as it is.
        let small = Data("tiny".utf8)
        #expect(ImportScratch.spilled(small) == small)

        // Read from a file that is then removed (a share batch, a drop's temporary copy): still all there.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("scratch-test-\(UUID().uuidString).bin")
        try bytes.write(to: url)
        let read = try ImportScratch.contents(of: url)
        try FileManager.default.removeItem(at: url)
        #expect(read == bytes)
    }

    @Test func theCopyOfALockedFileIsDeletedAllTheSame() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "locked-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folder = directory.appending(path: "Scans", directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { ImportScratch.remove(directory) }

        let bytes = Data((0..<1_000_013).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        let original = folder.appending(path: "locked.bin")
        try bytes.write(to: original)
        try manager.setAttributes([.immutable: true], ofItemAtPath: original.path)
        // A link among the copies leads to a file that isn't ours to unlock.
        try manager.createSymbolicLink(at: folder.appending(path: "link"), withDestinationURL: original)

        let before = scratchFiles(ofSize: bytes.count)
        #expect(try ImportScratch.contents(of: original) == bytes)
        #expect(scratchFiles(ofSize: bytes.count).subtracting(before).isEmpty)

        // The same for a folder with a locked file in it.
        let copy = directory.appending(path: "Copy", directoryHint: .isDirectory)
        try manager.copyItem(at: folder, to: copy)
        ImportScratch.remove(copy)
        #expect(!manager.fileExists(atPath: copy.path))
        #expect(try manager.attributesOfItem(atPath: original.path)[.immutable] as? Bool == true)
    }

    @Test func onlyWhatAnImportLeftBehindIsCleared() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "leftovers-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: directory) }
        // Two folders the system could have made: one with a project bundle for the save dialog, one with something else beside it.
        let (exported, mixed) = (UUID().uuidString, UUID().uuidString)
        for folder in ["DroppedImports/one", "DroppedImports/two", "intent-import-1", "Something else", exported, mixed, UUID().uuidString] {
            try manager.createDirectory(at: directory.appending(path: folder), withIntermediateDirectories: true)
        }
        try Data([1]).write(to: directory.appending(path: "ImportScratch-1"))
        try Data([1]).write(to: directory.appending(path: "MultiScan Export 1"))
        try Data([1]).write(to: directory.appending(path: "\(exported)/Ledger.jservicesmultiscan"))
        try Data([1]).write(to: directory.appending(path: "\(mixed)/Ledger.jservicesmultiscan"))
        try Data([1]).write(to: directory.appending(path: "\(mixed)/Ledger.txt"))

        let found = ImportScratch.leftovers(in: directory)
        #expect(Set(found.map(\.lastPathComponent)) == ["one", "two", "intent-import-1", "ImportScratch-1", exported])
    }

    /// iPhone and iPad: a project file that was handed over, and whose import never ended.
    @Test func aDeliveredFileIsClearedWhenItIsNoLongerTheLatest() throws {
        let inbox = FileManager.default.temporaryDirectory.appending(path: "Inbox-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: inbox) }
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        for name in ["Ledger.jservicesmultiscan", "Notes.txt"] { try Data([1]).write(to: inbox.appending(path: name)) }
        // The app may just be opening it.
        #expect(ImportScratch.abandonedDeliveries(in: inbox, before: Date(timeIntervalSinceNow: -86_400)).isEmpty)
        #expect(ImportScratch.abandonedDeliveries(in: inbox, before: Date(timeIntervalSinceNow: 60)).map(\.lastPathComponent) == ["Ledger.jservicesmultiscan"])
        #expect(ImportScratch.abandonedDeliveries(in: inbox.appending(path: "missing"), before: .now).isEmpty)
    }

    @Test func aFileThatIsCutShortAfterwardsDoesNotReachTheImport() throws {
        let bytes = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("picked-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        try bytes.write(to: url)

        let held = try ImportScratch.contents(of: url)

        // Someone else's file, and they empty it while the import still holds its scans. The import has its own copy.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.close()
        #expect(try Data(contentsOf: url).isEmpty)
        #expect(held == bytes)
    }
}
