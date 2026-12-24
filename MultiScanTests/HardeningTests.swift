//
//  HardeningTests.swift
//  MultiScanTests
//
//  What the review of the import path, the recognition client, persistence, the text engine and navigation turned up — each test is a case that used to crash, lose something, or quietly do the wrong thing. Also the place for the test of a later fix that belongs to no other suite.
//

import Foundation
import SwiftData
import Testing
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import MultiScan

@Suite("Hardening")
struct HardeningTests {
    let container = Fixtures.container()

    // MARK: Input from outside

    @Test func aPageBoxNoBitmapCanHoldIsRefusedInsteadOfTrapping() {
        // A letter page at 300 DPI.
        #expect(PDFImportService.pixelDimension(2550.7) == 2550)
        // A PDF may declare a page 1e35 points wide. The 18 MP cap bounds its *area* (so the scale shrinks), not this side — converting it to `Int` used to take the app down.
        #expect(PDFImportService.pixelDimension(1.3e21) == nil)
        #expect(PDFImportService.pixelDimension(.infinity) == nil)
        #expect(PDFImportService.pixelDimension(.nan) == nil)
        #expect(PDFImportService.pixelDimension(0.4) == nil)
        #expect(PDFImportService.pixelDimension(-12) == nil)
    }

    @Test func anAttachmentThatIsAFolderIsUnknownNotACrash() {
        // RTFD can carry a folder or package as an attachment. Asking such a wrapper for its file contents raises an Objective-C exception.
        let attachment = NSTextAttachment()
        let wrapper = FileWrapper(directoryWithFileWrappers: [:])
        wrapper.preferredFilename = "picture.\(InlineAttachments.captureFileExtension)"
        attachment.fileWrapper = wrapper
        #expect(InlineAttachments.kind(of: attachment) == .unknown)
    }

    @Test func aLongNameStillMakesAFileName() {
        let name = String(repeating: "書", count: 200)
        let richText = RichText(rtfData: nil, plainText: "x", suggestedName: name)
        // A file name may be 255 bytes; the extension and " — Page 7" come on top of this.
        #expect(richText.fileBaseName.utf8.count <= 180)
        #expect(!richText.fileBaseName.isEmpty)
    }

    // MARK: What a model answers

    @Test func onlyAReasoningBlockThatOpensTheAnswerIsRemoved() {
        #expect(ModelTranscriber.cleanedTranscript("  <think>hm</think>\n<THINK>more</think>Text") == "Text")
        // The tag printed on the page itself is the page's text.
        let manual = "Reasoning models wrap their thoughts in <think> tags.\nThe answer follows."
        #expect(ModelTranscriber.cleanedTranscript(manual) == manual)
    }

    @Test func aPageThatIsACodeListingStaysOne() {
        let listing = "```python\ndef __init__(self):\n    pass\n```"
        // The transcriber keeps it — and so does the converter, which used to unwrap it and read the code as markdown ("__init__" became a bold "init").
        #expect(ModelTranscriber.cleanedTranscript(listing) == listing)
        #expect(MarkdownTranscriptConverter.stripOuterCodeFence(listing) == listing)
        #expect(MarkdownTranscriptConverter.attributedString(fromMarkdown: listing).string.contains("__init__"))
    }

    @Test func nestedListItemsKeepTheirOwnMarkers() {
        let inBullets = MarkdownTranscriptConverter.attributedString(fromMarkdown: "1. first\n2. second\n   - inner bullet").string
        #expect(inBullets.contains("• inner bullet"))
        #expect(!inBullets.contains("2. inner bullet"))

        let inNumbers = MarkdownTranscriptConverter.attributedString(fromMarkdown: "- item a\n  1. inner one\n  2. inner two").string
        #expect(inNumbers.contains("1. inner one"))
        #expect(inNumbers.contains("2. inner two"))
    }

    @Test func aListItemOfTwoParagraphsHasOneMarker() {
        let markdown = "1. first item\n\n   still the first item\n2. second item\n   - inner bullet\n\n   back in the second item\n3. third item"
        let text = MarkdownTranscriptConverter.attributedString(fromMarkdown: markdown).string
        // Each paragraph of an item used to get the item's marker again: "1. first item / 1. still the first item".
        #expect(text.components(separatedBy: "1. ").count == 2)
        #expect(text.components(separatedBy: "2. ").count == 2)
        #expect(text.components(separatedBy: "• ").count == 2)
        let lines = text.components(separatedBy: "\n")
        #expect(lines.contains("still the first item"))
        #expect(lines.contains("back in the second item"))
        #expect(lines.contains("3. third item"))
    }

    @Test func aServersErrorIsReadWhetherItIsAnObjectOrAString() async {
        func stream(_ text: String) -> AsyncStream<UInt8> {
            AsyncStream { continuation in
                for byte in Array(text.utf8) { continuation.yield(byte) }
                continuation.finish()
            }
        }
        let reason = "model 'page-reader' not found"
        let responses = [
            // In a stream, as a bare string (Ollama) and in the OpenAI shape. The string form used to be skipped, and the page reported as "the model returned no text".
            "data: {\"error\":\"\(reason)\"}\n\n",
            "data: {\"error\":{\"message\":\"\(reason)\",\"type\":\"invalid_request_error\"}}\n\n",
            // As one JSON document.
            "{\"error\":\"\(reason)\"}",
        ]
        for response in responses {
            do {
                _ = try await ModelServerTranscriber.collect(stream(response))
                Issue.record("No error for \(response)")
            } catch ModelTranscriptionError.server(_, let message) {
                #expect(message == reason)
            } catch {
                Issue.record("\(error) for \(response)")
            }
        }
        // And as the body of a failed request.
        #expect(ModelServerTranscriber.errorMessage(from: Data("{\"error\":\"\(reason)\"}".utf8)) == reason)
        // A null error is no error.
        let fine = try? await ModelServerTranscriber.collect(stream("data: {\"error\":null,\"choices\":[{\"delta\":{\"content\":\"text\"}}]}\n\ndata: [DONE]\n\n"))
        #expect(fine?.text == "text")
    }

    @Test func aServerThatRefusesTheOptionalFieldsIsAskedAgainWithoutThem() {
        // 400 is the OpenAI dialect's refusal; servers on a validating framework say 422.
        #expect(ModelServerTranscriber.refusesOptionalFields(status: 400))
        #expect(ModelServerTranscriber.refusesOptionalFields(status: 422))
        #expect(!ModelServerTranscriber.refusesOptionalFields(status: 401))
        #expect(!ModelServerTranscriber.refusesOptionalFields(status: 404))
        #expect(!ModelServerTranscriber.refusesOptionalFields(status: 500))
    }

    @Test func onlyAChapterCanBeFolded() {
        let document = Fixtures.makeProject(texts: ["front", "matter", "one", "more"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        pages[2].sectionTitle = "Chapter One"
        let sections = ChapterSections.sections(for: pages)
        #expect(sections.map(\.title) == [nil, "Chapter One"])

        // Both first pages are in the fold state — the leading one because it opened a chapter when it was folded and has lost its mark since. It has no header to unfold it with, so it is never folded.
        let collapsed: Set<PersistentIdentifier> = [sections[0].id, sections[1].id]
        #expect(!sections[0].isFolded(in: collapsed))
        #expect(sections[1].isFolded(in: collapsed))
        #expect(!sections[1].isFolded(in: []))
    }

    @Test func theTitlePromptKeepsItsInstructionHoweverMuchEvidenceThereIs() {
        let line = String(repeating: "evidence ", count: 13)
        var dossier = ProjectTitleSuggester.Dossier()
        dossier.pageCount = 300
        dossier.firstPageLines = Array(repeating: line, count: 8)
        dossier.secondPageLines = Array(repeating: line, count: 5)
        dossier.lastPageLines = Array(repeating: line, count: 5)
        dossier.chapterTitles = Array(repeating: line, count: 6)
        let prompt = ProjectTitleSuggester.prompt(for: dossier)
        #expect(prompt.count <= 1800)
        // What tells the model it may answer "no title" is the last thing in the prompt; cutting the prompt at the limit used to drop it.
        #expect(prompt.hasSuffix("answer with an empty title and confidence 0."))
    }

    @Test func thePerPageDeadlineStaysWithinReason() {
        let settings = OCREngineSettings(defaults: Fixtures.defaults("hardening"))
        settings.transformerTimeout = 0
        #expect(settings.configuration.transformerTimeout == 5)
        // Too large for `Duration`: this trapped on the first page.
        settings.transformerTimeout = 1e21
        #expect(settings.configuration.transformerTimeout == 3600)
        settings.transformerTimeout = 120
        #expect(settings.configuration.transformerTimeout == 120)
    }

    @Test func anAPIKeyBelongsToOneServer() {
        let origin = ModelServerCredentialStore.origin
        #expect(origin(URL(string: "http://localhost:1234/v1")!) == "http://localhost:1234")
        #expect(origin(URL(string: "HTTP://LocalHost:1234")!) == "http://localhost:1234")
        #expect(origin(URL(string: "https://llm.example.com/v1")!) == "https://llm.example.com:443")
        // A different port, or a host one letter short, is a different server.
        #expect(origin(URL(string: "http://localhost:11434/v1")!) != origin(URL(string: "http://localhost:1234/v1")!))
        #expect(origin(URL(string: "https://llm.example.co/v1")!) != origin(URL(string: "https://llm.example.com/v1")!))
        // What appears in messages and in `Page.ocrEngine` carries no credentials.
        #expect(ModelServerCredentialStore.displayAddress(of: URL(string: "http://user:secret@host.local:8080/v1")!) == "http://host.local:8080/v1")
    }

    @Test func aPasswordInTheServersAddressIsNotStored() {
        let key = "ocrLMStudioBaseURL"
        let defaults = Fixtures.defaults("hardening")
        // Left by a build that stored any address: gone from the preferences as soon as they are read.
        defaults.set("http://user:secret@host.local:8080/v1", forKey: key)
        let settings = OCREngineSettings(defaults: defaults)
        #expect(settings.serverBaseURL.absoluteString == "http://host.local:8080/v1")
        #expect(settings.configuration.serverBaseURL.absoluteString == "http://host.local:8080/v1")
        #expect(defaults.string(forKey: key) == "http://host.local:8080/v1")

        settings.serverBaseURL = URL(string: "http://user:secret@other.local:1234")!
        #expect(defaults.string(forKey: key) == "http://other.local:1234")

        #expect(ModelServerCredentialStore.hasCredentials(URL(string: "http://user@host.local")!))
        #expect(!ModelServerCredentialStore.hasCredentials(URL(string: "http://host.local:8080/v1")!))
    }

    // MARK: Imports

    @Test func theJournalKnowsWhetherAnImportsPagesAllWentIn() throws {
        let defaults = Fixtures.defaults("hardening")
        let project = UUID()
        var entry = ImportJournal.Entry(configuration: .default, smartSeparate: false, optimize: false, isNewProject: true, placeholderName: nil)
        entry.expectedPageCount = 300
        entry.pagesInserted = false
        ImportJournal.set(entry, for: project, in: defaults)
        #expect(ImportJournal.load(from: defaults)[project]?.pagesInserted == false)

        ImportJournal.markPagesInserted(for: project, in: defaults)
        let stored = try #require(ImportJournal.load(from: defaults)[project])
        #expect(stored.pagesInserted == true)
        #expect(stored.expectedPageCount == 300)

        // An entry written before these fields existed still reads, and says nothing either way.
        let older = #"{"engineKind":"vision","serverBaseURL":"http://localhost:1234/v1","serverModelID":"","smartSeparate":false,"optimize":false,"isNewProject":true}"#
        let decoded = try JSONDecoder().decode(ImportJournal.Entry.self, from: Data(older.utf8))
        #expect(decoded.pagesInserted == nil)
        #expect(decoded.expectedPageCount == nil)
    }

    @Test func anInterruptedImportSaysHowMuchOfItArrived() {
        let partial = ProjectImportPipeline.interruptedImportNotice(projectName: "Field Notes", pagesPresent: 96, pagesExpected: 300)
        #expect(partial.message.contains("Field Notes"))
        #expect(partial.message.contains("96"))
        #expect(partial.message.contains("300"))
        let none = ProjectImportPipeline.interruptedImportNotice(projectName: "Field Notes", pagesPresent: 0, pagesExpected: 300)
        #expect(none.message != partial.message)
    }

    // MARK: The export cache when a scan is separated

    /// What `PageSeparationService.separate` does to the page list: the first page keeps its number, a new page goes in right after it, later pages move up.
    private func separateFirstPage(of document: Document) -> (first: Page, second: Page) {
        let pages = Fixtures.sortedPages(of: document)
        for page in pages where page.pageNumber > 1 { page.pageNumber += 1 }
        let second = Page(pageNumber: 2, text: "A2", imageData: nil)
        second.document = document
        document.pages?.append(second)
        document.totalPages += 1
        pages[0].attributedText = NSAttributedString(string: "A1", attributes: [.font: PageTextStyle.storageFont])
        return (pages[0], second)
    }

    @Test func separatingUpdatesTheCacheInOneStep() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        let halves = separateFirstPage(of: document)
        TextExportCacheService.recordSeparation(of: halves.first, into: halves.second, in: document)

        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages.map(\.pageNumber) == [1, 2, 3, 4])
        #expect(cache.pages.map(\.plainText) == ["A1", "A2", "B", "C"])
    }

    @Test func separatingAProjectWithoutACacheDoesNotAddThePageTwice() throws {
        let document = Fixtures.makeProject(texts: ["A", "B", "C"], in: container.mainContext)
        // A project from before the cache existed (or one whose cache is an older version).
        document.textExportCache = nil
        let halves = separateFirstPage(of: document)
        TextExportCacheService.recordSeparation(of: halves.first, into: halves.second, in: document)

        // Rebuilt from the pages as they are. Done as "replace the first entry, then insert the second", the rebuild was shifted again and the second page added once more: five entries, a cache that never matched the pages afterwards.
        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        #expect(cache.pages.map(\.plainText) == ["A1", "A2", "B", "C"])
    }

    // MARK: Windows and requests

    @Test func oneWindowTakesAnOpenRequest() {
        let router = AppRouter()
        router.open(project: UUID())
        let request = router.openRequest!
        #expect(router.claim(request, by: UUID(), isInBackground: false))
        // Every window observes the router; the others leave the request to the first.
        #expect(!router.claim(request, by: UUID(), isInBackground: false))

        router.open(project: request.projectUUID)
        #expect(router.claim(router.openRequest!, by: UUID(), isInBackground: false))
    }

    @Test func aDeletionWaitsForTheWindowToLetGo() async {
        let router = AppRouter()
        let window = UUID()
        let project = UUID()
        router.window(window, isShowing: project)

        let clock = ContinuousClock()
        let started = clock.now
        // A window that takes its time (a sheet still on its way out, a scene in the background): longer than the fixed moment the deleter used to wait.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            router.window(window, isShowing: nil)
        }
        await router.closeWindows(showing: [project])
        #expect(!router.isShowing(project))
        #expect(clock.now - started >= .milliseconds(400))
    }

    // MARK: The editor

    @Test func aPageWhoseFormattedTextCannotBeReadShowsItsPlainText() {
        let document = Fixtures.makeProject(texts: ["The only copy left"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        // A blob this build can't decode.
        page.richTextData = Data([0x00, 0x01, 0x02, 0x03])
        #expect(RichTextArchiver.decodedText(from: page.richTextData) == nil)

        // An empty editor here looks like an empty page, and the first keystroke would save over the plain-text mirror too.
        let controller = PageTextController(page: page)
        #expect(controller.plainText == "The only copy left")
    }

    @Test func textGoesBackToTheStorageSizeFromTheSizeItWasShownAt() throws {
        let shown = NSAttributedString(string: "Body", attributes: [.font: PlatformFont.systemFont(ofSize: 17)])
        // Shown at 17 pt, saved knowing that: ordinary body text.
        let stored = RichTextArchiver.normalizedForStorage(shown, displayBaseSize: 17)
        let font = try #require(stored.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont)
        #expect(font.pointSize == PageTextStyle.storageFontSize)

        // Measured against a body size the text was never given (the user raised the text size to 23 pt while the page was open), the same text is taken for small print — which is what the editor used to store.
        let mistaken = RichTextArchiver.normalizedForStorage(shown, displayBaseSize: 23)
        let small = try #require(mistaken.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont)
        #expect(small.pointSize < PageTextStyle.storageFontSize)
    }

    @Test func anIllustrationDeletedFromTheTextGoesAndComesBackWithIt() throws {
        let document = Fixtures.makeProject(texts: ["Line one"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let capture = PageCapture(page: page, imageData: Data([1, 2, 3]), thumbnailData: nil, normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.4), pixelSize: CGSize(width: 100, height: 80), isDraft: true)
        container.mainContext.insert(capture)
        page.captures?.append(capture)
        let id = try #require(capture.uuid)

        let controller = PageTextController(page: page)
        controller.insertCapture(capture)
        let withIllustration = NSAttributedString(attributedString: page.attributedText)
        #expect(page.unwrappedCaptures.count == 1)

        // Selected and deleted like any character — not through "Remove Illustration".
        controller.performEdit(actionName: "Delete") { text in
            if let range = InlineAttachments.range(ofCapture: id, in: text) { text.deleteCharacters(in: range) }
        }
        controller.saveNow()
        // Its model goes with it: left behind, a draft kept being reported with nothing on screen to clear it, and reading the page again put the illustration back.
        #expect(InlineAttachments.captureIDs(in: page.attributedText).isEmpty)
        #expect(page.unwrappedCaptures.isEmpty)

        // The deletion is undone: the reference is back in the text, and so is the illustration, as it was.
        controller.performEdit(actionName: "Undo") { text in
            text.setAttributedString(RichTextArchiver.normalizedForDisplay(withIllustration))
        }
        controller.saveNow()
        let restored = try #require(page.unwrappedCaptures.first)
        #expect(restored.uuid == id)
        #expect(restored.isDraft)
        #expect(restored.imageData == Data([1, 2, 3]))
    }

    @Test func anIllustrationTheEditorNeverHadIsNotItsToDelete() throws {
        let document = Fixtures.makeProject(texts: ["Line one"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        // A capture whose reference isn't in the page's text (it reached this device ahead of the text).
        let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), pixelSize: CGSize(width: 10, height: 10))
        container.mainContext.insert(capture)
        page.captures?.append(capture)

        let controller = PageTextController(page: page)
        controller.performEdit(actionName: "Type") { text in
            text.append(NSAttributedString(string: " and more", attributes: [.font: PageTextStyle.displayFont]))
        }
        controller.saveNow()
        #expect(page.plainText == "Line one and more")
        #expect(page.unwrappedCaptures.count == 1)
    }

    #if os(macOS)
    private func tableText(before: String, after: String) throws -> NSAttributedString {
        let font = PageTextStyle.storageFont
        let table = TextTableModel(rows: [["Name", "Qty"], ["Bolts", "12"]])
        let attachment = try #require(InlineAttachments.makeTableAttachment(table))
        let text = NSMutableAttributedString(string: before, attributes: [.font: font])
        text.append(InlineAttachments.attributedString(for: attachment, font: font))
        text.append(NSAttributedString(string: after, attributes: [.font: font]))
        return text
    }

    private func tables(in text: NSAttributedString) -> [TextTableModel] {
        var found: [TextTableModel] = []
        InlineAttachments.enumerateAttachments(in: text) { attachment, _ in
            if case .table(let table) = InlineAttachments.kind(of: attachment) { found.append(table) }
        }
        return found
    }

    @Test func aTableRightAfterTextKeepsItsFirstCell() throws {
        // No line break between the text and the table's attachment.
        let stored = try tableText(before: "intro", after: "\noutro")
        let expanded = TextTableRendering.expandingTableAttachments(in: stored, font: PageTextStyle.displayFont)
        let collapsed = TextTableRendering.collapsingTables(in: expanded)

        let table = try #require(tables(in: collapsed).first)
        #expect(table.rows == [["Name", "Qty"], ["Bolts", "12"]])
        #expect(collapsed.string.hasPrefix("intro\n"))
    }

    @Test func removingLineBreaksLeavesATableATable() throws {
        let document = Fixtures.makeProject(texts: ["placeholder"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        page.attributedText = try tableText(before: "First line\nsecond line\n", after: "\nLast line\nof all")

        let controller = PageTextController(page: page)
        controller.removeLineBreaks()

        let saved = page.attributedText
        let table = try #require(tables(in: saved).first)
        #expect(table.rows == [["Name", "Qty"], ["Bolts", "12"]])
        // The lines around it were joined.
        #expect(page.plainText.contains("First line second line"))
        #expect(page.plainText.contains("Last line of all"))
    }
    #endif

    // MARK: Reading a project without loading it

    @Test func theSmallColumnsOfAProjectsPagesAreItsPages() throws {
        let document = Fixtures.makeProject(texts: ["one", "two", "three"], in: container.mainContext)
        let other = Fixtures.makeProject(named: "Other", texts: ["x"], in: container.mainContext)
        Fixtures.sortedPages(of: document)[1].isDone = true

        // Same pages as the relationship — the unsaved review mark included — and nobody else's.
        let pages = document.lightweightPages()
        #expect(Set(pages.map(\.persistentModelID)) == Set(document.unwrappedPages.map(\.persistentModelID)))
        #expect(pages.map(\.pageNumber).sorted() == [1, 2, 3])
        #expect(pages.count(where: \.isDone) == 1)
        #expect(other.lightweightPages().count == 1)
        #expect(document.lastModifiedPage != nil)
    }

    @Test func aPageReadByItsSmallColumnsStillHasEverythingElse() throws {
        // On disk, and through a second container: only there is a page a row that can be loaded in part.
        let folder = FileManager.default.temporaryDirectory.appending(path: "lightweight-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func open() throws -> ModelContainer {
            try ModelContainer(
                for: Document.self, Page.self, PageCapture.self, SharedScan.self, SchemaMetadata.self,
                configurations: ModelConfiguration(url: folder.appending(path: "store.sqlite"), cloudKitDatabase: .none)
            )
        }
        let thumbnail = Data(repeating: 7, count: 20_000)
        do {
            let context = ModelContext(try open())
            let document = Fixtures.makeProject(named: "On disk", texts: ["first page", "second page"], in: context)
            for page in document.unwrappedPages {
                page.thumbnailData = thumbnail
                page.isDone = page.pageNumber == 2
            }
            try context.save()
        }

        let context = ModelContext(try open())
        let document = try #require(try context.fetch(FetchDescriptor<Document>()).first)
        let pages = document.lightweightPages().sorted { $0.pageNumber < $1.pageNumber }
        #expect(pages.map(\.pageNumber) == [1, 2])
        #expect(pages.map(\.isDone) == [false, true])
        // What wasn't loaded comes when it is asked for, and a write to such a page is an ordinary write.
        #expect(pages[0].plainText == "first page")
        #expect(pages[1].thumbnailData == thumbnail)
        #expect(pages[1].attributedText.string == "second page")
        pages[0].attributedText = NSAttributedString(string: "rewritten", attributes: [.font: PageTextStyle.storageFont])
        try context.save()
        #expect(SchemaValidationService.validateDocument(document).isEmpty)

        let reopened = ModelContext(try open())
        let saved = try #require(try reopened.fetch(FetchDescriptor<Document>()).first)
        #expect(Fixtures.sortedPages(of: saved).map(\.plainText) == ["rewritten", "second page"])
        #expect(Fixtures.sortedPages(of: saved)[0].thumbnailData == thumbnail)
    }

    // MARK: The Digest

    @Test func theDigestsHeadingsAndMarkersScaleWithItsTextOnce() async throws {
        let font = PageTextStyle.storageFont
        func snapshot(_ number: Int, _ text: String, chapter: String? = nil) -> TextExporter.PageSnapshot {
            var snapshot = TextExporter.PageSnapshot(pageNumber: number, fileName: nil, textData: RichTextArchiver.richTextData(from: NSAttributedString(string: text, attributes: [.font: font])), wordCount: nil, charCount: nil)
            snapshot.sectionTitle = chapter
            return snapshot
        }
        let snapshots = [snapshot(1, "It was a dark", chapter: "One"), snapshot(2, "and stormy night.")]
        var typography = DigestTypography.default
        typography.fontSize = 26
        typography.showsPageMarkers = true

        let content = await DigestComposer.content(from: snapshots, showsChapterHeadings: true, showsPageMarkers: true)
        let digest = await DigestComposer.typeset(content, typography: typography).attributedText
        let string = digest.string as NSString
        func size(at needle: String) throws -> CGFloat {
            let range = string.range(of: needle)
            try #require(range.location != NSNotFound)
            return try #require(digest.attribute(.font, at: range.location, effectiveRange: nil) as? PlatformFont).pointSize
        }
        // Body text at the size asked for; the chapter title 1.6× that (it used to be scaled a second time: 83 pt here); a page marker smaller than the body (it came out larger).
        #expect(abs(try size(at: "dark") - 26) < 0.01)
        #expect(abs(try size(at: "One") - 26 * 1.6) < 0.01)
        #expect(abs(try size(at: "⟨2⟩") - 26 * 0.6) < 0.01)
        // Pages flow into each other with one space, set at the body's size.
        #expect(string.contains("dark ⟨2⟩ and stormy"))
        #expect(abs(try size(at: " ⟨2⟩") - 26) < 0.01)
        #expect(digest.attribute(DigestComposer.pageMarkerAttribute, at: string.range(of: "⟨2⟩").location, effectiveRange: nil) == nil)

        // The view keeps the joined text and only typesets it again: the same result as from scratch.
        typography.fontSize = 14
        typography.kerning = 0.5
        let restyled = await DigestComposer.typeset(content, typography: typography).attributedText
        let joinedAgain = await DigestComposer.content(from: snapshots, showsChapterHeadings: true, showsPageMarkers: true)
        let fresh = await DigestComposer.typeset(joinedAgain, typography: typography).attributedText
        #expect(restyled.isEqual(to: fresh))
        #expect(restyled.attribute(.kern, at: 0, effectiveRange: nil) as? Double == 0.5)
    }

    @Test func illustrationsLentToTheDigestAreGivenBack() async throws {
        let document = Fixtures.makeProject(texts: ["a", "b"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let captures = pages.map { page -> PageCapture in
            let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), pixelSize: CGSize(width: 10, height: 10))
            container.mainContext.insert(capture)
            page.captures?.append(capture)
            return capture
        }
        let ids = try captures.map { try #require($0.uuid) }
        let store = CaptureImageStore.shared

        let borrowed = await store.holdForReading(captures)
        #expect(borrowed == Set(ids))
        #expect(store.info(for: ids[1]) != nil)

        // The editor opens the first page meanwhile, and keeps that illustration when the Digest closes.
        store.hold(captures[0])
        store.release(borrowed)
        #expect(store.info(for: ids[0]) != nil)
        #expect(store.info(for: ids[1]) == nil)
        store.release([ids[0]])
        #expect(store.info(for: ids[0]) == nil)
    }
}
