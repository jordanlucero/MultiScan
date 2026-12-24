//
//  AppIntentTests.swift
//  MultiScanTests
//
//  What the App Intents do besides calling `ProjectStore` (see `ProjectStoreTests`): naming and progress of Start New Project, and what a project hands over as a file or text.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("App intents")
struct AppIntentTests {

    // MARK: Start New Project

    @Test func aProjectIsNamedAfterItsOnlyFile() {
        func name(_ given: String?, _ files: String...) -> (name: String?, allowsAutomaticTitle: Bool) {
            CreateProjectIntent.projectName(given: given, files: files.map { URL(fileURLWithPath: "/staging/\($0)") })
        }
        #expect(name(nil, "Lease 2026.pdf") == ("Lease 2026", false))
        #expect(name("  ", "Lease 2026.pdf") == ("Lease 2026", false))
        // What a scanner calls everything, and what a file without a name is staged as, may be replaced.
        #expect(name(nil, "Scan 0001.pdf") == ("Scan 0001", true))
        #expect(name(nil, "file-1.jpg") == ("file-1", true))
        // The shortcut's own name stays, whatever it is.
        #expect(name(" Scan ", "Lease 2026.pdf") == ("Scan", false))
        // Several files: the date.
        #expect(name(nil, "Lease 2026.pdf", "Bylaws.pdf") == (nil, true))
    }

    @Test func theProgressMovesBeforeTheFirstPageIsReadAndNeverGoesBack() {
        let progress = Progress()
        let reporter = NewProjectProgress(progress)
        var last = progress.completedUnitCount
        #expect(last == 0)

        // An hour of waiting for other imports: every step counts, and there is always room for the next.
        for _ in 0..<3600 {
            reporter.somethingMoved()
            #expect(progress.completedUnitCount > last)
            last = progress.completedUnitCount
        }
        #expect(progress.fractionCompleted < 0.3)

        for page in 1...10 {
            reporter.pagesRead(Double(page) / 10)
            #expect(progress.completedUnitCount > last)
            last = progress.completedUnitCount
            // Another import's news is of no interest any more.
            reporter.somethingMoved()
            #expect(progress.completedUnitCount == last)
        }
        #expect(progress.completedUnitCount == progress.totalUnitCount)
    }

    // MARK: A project handed to another app

    @Test func anExportedProjectSaysWhereItsIllustrationsWere() async throws {
        // `ProjectEntity` reads the app's own store, which is in memory here.
        let context = AppModelContainer.shared.mainContext
        // Longer than a file name may be, with a character it may not have.
        let document = Fixtures.makeProject(named: "Plates/" + String(repeating: "x", count: 300), texts: ["Before"], in: context)
        defer {
            context.delete(document)
            try? context.save()
        }
        let page = document.sortedPages[0]
        let image = Fixtures.jpegData(Fixtures.scanImage(width: 60, height: 40, columns: []))
        let capture = PageCapture(page: page, imageData: image, thumbnailData: nil, normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1), pixelSize: CGSize(width: 60, height: 40))
        page.captures?.append(capture)
        let text = NSMutableAttributedString(attributedString: page.attributedText)
        text.append(InlineAttachments.attributedString(for: InlineAttachments.makeCaptureAttachment(captureID: try #require(capture.uuid)), font: PageTextStyle.storageFont))
        page.attributedText = text
        try context.save()

        let id = try #require(document.uuid)
        let entity = try #require(await ProjectStore.shared.projectEntity(uuid: id))
        let note = String(localized: "[Illustration]")
        let plain = try await entity.exported(as: .utf8PlainText)
        #expect(String(decoding: plain, as: UTF8.self).contains(note))
        // By way of a file, named after the project.
        let rtf = try await entity.exported(as: .rtf)
        #expect(RichTextArchiver.decodedText(from: rtf)?.string.contains(note) == true)
    }

    @Test func aFileNameIsShortEnoughAndHasNoSeparators() {
        #expect(RichText.fileBaseName(for: "A/B: Test") == "A-B- Test")
        #expect(RichText.fileBaseName(for: String(repeating: "書", count: 300)).utf8.count <= 180)
        #expect(!RichText.fileBaseName(for: "  ").isEmpty)
    }
}
