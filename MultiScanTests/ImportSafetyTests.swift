//
//  ImportSafetyTests.swift
//  MultiScanTests
//
//  The parts of an import that deal with what comes from outside the app: file names chosen by another app or a shortcut, a PDF that renders only in part, and where the scans of an import are held while it runs.
//

import Foundation
import Testing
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

        // A long list is cut short.
        let many = try #require(ProjectImportPipeline.skippedPagesFailure(fileName: "book.pdf", pages: Array(1...40)))
        #expect(many.message.contains("…"))
        #expect(!many.message.contains("13"))
    }

    // MARK: Where an import's scans live

    @Test func scratchDataIsTheSameBytesAndOutlivesItsFile() throws {
        let bytes = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

        // Made in memory, moved out of it: identical, and nothing left in the temporary directory.
        let before = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        let spilled = ImportScratch.spilled(bytes)
        #expect(spilled == bytes)
        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        #expect(after.subtracting(before).filter { $0.hasPrefix("ImportScratch-") }.isEmpty)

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
