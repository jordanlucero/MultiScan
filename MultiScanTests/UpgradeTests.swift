//
//  UpgradeTests.swift
//  MultiScanTests
//
//  Libraries from earlier versions, as those versions left them, going through the launch pass (`ProjectMaintenance.backfillIdentityAndPlainText`). What goes wrong here is lost for good: the first edit of a page that opened blank writes over what was stored.
//
//  The rows are put back into the shape the old version stored, with the old version's own encoding:
//  - **1.6** (tag `1.6-469`): `Page.richTextData` is `JSONEncoder().encode(AttributedString)`; no `uuid`, no `plainText`, and an export cache of version 1.
//  - **1.5** (tag `1.5-322`): the text was in a property the current model doesn't have, so opening the library leaves `richTextData` empty. The export cache, version 1 as well, still holds the text.
//
//  Each has a second case: the library was opened once by a build that couldn't read it, which marked the empty mirrors as current.
//

import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import MultiScan

/// SwiftUI, needed for the fonts 1.x put into its text, has a `Document` of its own.
private typealias Document = MultiScan.Document

@Suite("Upgrading a library")
struct UpgradeTests {
    let container = Fixtures.container()
    private var context: ModelContext { container.mainContext }

    // MARK: Fixtures

    /// `TextExportCache` as 1.5 and 1.6 declared it.
    private struct OldCache: Encodable {
        struct Entry: Encodable {
            var pageNumber: Int
            var fileName: String?
            var richText: AttributedString
            var wordCount = 0
            var charCount = 0
        }
        var version = 1
        var pages: [Entry]
    }

    private static let importDate = Date(timeIntervalSinceReferenceDate: 790_000_000.25)

    private enum Release { case version15, version16 }

    /// A project as `release` left it. `wasOpenedBefore`: a build that couldn't read it has been there.
    private func oldProject(named name: String = "Old book", from release: Release, texts: [AttributedString], wasOpenedBefore: Bool = false, in context: ModelContext? = nil) throws -> Document {
        let context = context ?? self.context
        let document = Document(name: name, totalPages: texts.count)
        context.insert(document)
        document.createdAt = Self.importDate
        document.uuid = nil
        for (index, text) in texts.enumerated() {
            let page = Page(pageNumber: index + 1, text: "", imageData: nil, originalFileName: "page-\(index + 1).jpg")
            page.document = document
            document.pages?.append(page)
            page.createdAt = Self.importDate.addingTimeInterval(Double(index) / 100)
            page.lastModified = page.createdAt
            page.richTextData = release == .version16 ? try JSONEncoder().encode(text) : nil
            page.plainText = ""
            page.plainTextUpdatedAt = wasOpenedBefore ? page.lastModified : nil
            page.uuid = wasOpenedBefore ? UUID() : nil
        }
        document.textExportCache = try JSONEncoder().encode(OldCache(pages: texts.enumerated().map {
            OldCache.Entry(pageNumber: $0.offset + 1, fileName: "page-\($0.offset + 1).jpg", richText: $0.element)
        }))
        try context.save()
        return document
    }

    private func texts(of document: Document) -> [String] { document.sortedPages.map(\.attributedText.string) }

    private static let bookTexts: [AttributedString] = {
        var formatted = AttributedString("Plain, then ")
        var bold = AttributedString("bold")
        bold.font = .body.bold()
        formatted.append(bold)
        return ["Plain page one\nsecond line", "“Quotes”, a \"straight\" one, a tab\tand 📚", formatted]
    }()

    // MARK: 1.6

    @Test func unformattedTextFrom16IsABareJSONString() throws {
        for text in ["Plain page one\nsecond line", "“Quotes”, a \"straight\" one, a tab\tand 📚", "[1] in brackets", "{braces}"] {
            let data = try JSONEncoder().encode(AttributedString(text))
            #expect(data.first == UInt8(ascii: "\""))
            #expect(RichTextArchiver.decodedText(from: data)?.string == text)
        }
        #expect(RichTextArchiver.decodedText(from: try JSONEncoder().encode(AttributedString("")))?.length == 0)
    }

    @Test(arguments: [false, true])
    func aLibraryFrom16KeepsItsText(wasOpenedBefore: Bool) async throws {
        let document = try oldProject(from: .version16, texts: Self.bookTexts, wasOpenedBefore: wasOpenedBefore)
        let expected = Self.bookTexts.map { String($0.characters) }

        #expect(await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false) == 3)
        #expect(texts(of: document) == expected)
        #expect(document.sortedPages.map(\.plainText) == expected)
        #expect(document.sortedPages.allSatisfy { $0.plainTextUpdatedAt == $0.lastModified && !$0.isTextEditedSinceRead })
        let formatted = document.sortedPages[2].attributedText
        #expect((formatted.attribute(.font, at: formatted.length - 1, effectiveRange: nil) as? PlatformFont)?.isBold == true)

        let export = await TextExporter.export(document, options: .simple(separatePages: false))
        #expect(export.plainText == expected.joined(separator: " "))

        // The editor shows it.
        let controller = PageTextController(page: document.sortedPages[0])
        #expect(controller.snapshot.string == expected[0])

        #expect(await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false) == 0)
    }

    @Test func aBlankPageFrom16StaysBlankAndIsNotTouchedAgain() async throws {
        let document = try oldProject(from: .version16, texts: ["Text", ""])
        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        #expect(document.sortedPages.map(\.plainText) == ["Text", ""])
        #expect(document.sortedPages.allSatisfy { $0.recognitionState == .recognized })
        #expect(await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false) == 0)
        #expect(!context.hasChanges)
    }

    // MARK: 1.5

    @Test(arguments: [false, true])
    func aLibraryFrom15GetsItsTextBackFromTheOldCache(wasOpenedBefore: Bool) async throws {
        let document = try oldProject(from: .version15, texts: Self.bookTexts, wasOpenedBefore: wasOpenedBefore)
        let dates = document.sortedPages.map(\.lastModified)
        let expected = Self.bookTexts.map { String($0.characters) }

        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        #expect(texts(of: document) == expected)
        #expect(document.sortedPages.map(\.plainText) == expected)
        #expect(document.sortedPages.allSatisfy { $0.recognitionState == .recognized })
        #expect(document.sortedPages.map(\.lastModified) == dates)
        let formatted = document.sortedPages[2].attributedText
        #expect((formatted.attribute(.font, at: formatted.length - 1, effectiveRange: nil) as? PlatformFont)?.isBold == true)
    }

    @Test func theOldCacheIsReadBeforeANewOneReplacesIt() throws {
        // The launch pass hasn't come to this project yet, and something needs its cache.
        for write in [TextExportCacheService.rebuildCache(for:), { TextExportCacheService.reconcile($0) }] {
            let document = try oldProject(from: .version15, texts: ["One", "Two"])
            write(document)
            #expect(texts(of: document) == ["One", "Two"])
            #expect(TextExportCacheService.loadFreshCache(from: document)?.pages.map(\.plainText) == ["One", "Two"])
        }
    }

    @Test func recoveredTextGoesToTheRightPage() throws {
        let document = try oldProject(from: .version15, texts: ["One", "Two", "Three", "Four"])
        let pages = document.sortedPages
        // Since then, page 1 was typed anew, page 2 was moved behind page 3, and page 4 is a scan the cache doesn't know.
        pages[0].attributedText = NSAttributedString(string: "Typed anew")
        pages[1].pageNumber = 3
        pages[2].pageNumber = 2
        pages[3].originalFileName = "another.jpg"

        #expect(TextExportCacheService.recoverText(of: document) == 2)
        #expect(texts(of: document) == ["Typed anew", "Three", "Two", ""])
        #expect(pages[3].richTextData == nil)
    }

    @Test func pagesWhoseTextIsGoneSayThatTheyWereNotRead() async throws {
        // 1.4.2 and earlier: no cache to get anything back from.
        let document = try oldProject(from: .version15, texts: ["One", "Two"])
        document.textExportCache = nil
        // Read by this version, and without text: that isn't an old page.
        document.sortedPages[1].ocrEngine = "vision"

        // With sync on, the text may only be missing here.
        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: true)
        #expect(document.sortedPages.map(\.recognitionState) == [.recognized, .recognized])
        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        #expect(document.sortedPages.map(\.recognitionState) == [.pending, .recognized])
    }

    @Test func aPageThatHasOnlyItsPlainTextKeepsIt() async throws {
        // A preview build left the formatted text empty when it couldn't encode it, and wrote the plain text all the same. The old cache is older than that.
        let document = try oldProject(from: .version15, texts: ["From the old cache", "Also in the old cache"])
        let page = document.sortedPages[0]
        page.plainText = "The last copy"

        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        #expect(page.recognitionState == .recognized)
        #expect(page.plainText == "The last copy")
        // The page beside it did lose its text.
        #expect(texts(of: document) == ["The last copy", "Also in the old cache"])

        // Without a cache, too: "not read" would hide the text and offer to write over it.
        document.textExportCache = nil
        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        #expect(page.recognitionState == .recognized)
        #expect(page.plainText == "The last copy")
        #expect(PageTextController(page: page).snapshot.string == "The last copy")
    }

    // MARK: Text that can't be read

    @Test func aFailedDecodeIsToldFromAnEmptyPage() {
        #expect(RichTextArchiver.decodedText(from: nil)?.length == 0)
        #expect(RichTextArchiver.decodedText(from: Data())?.length == 0)
        #expect(RichTextArchiver.decodedText(from: Data("garbage".utf8)) == nil)
        #expect(RichTextArchiver.plainText(from: Data("garbage".utf8)) == nil)
    }

    @Test func aFailedDecodeDoesNotReplaceThePlainTextThatIsLeft() async throws {
        let document = Fixtures.makeProject(texts: ["The last copy"], in: context)
        let page = document.sortedPages[0]
        page.richTextData = Data("garbage".utf8)
        page.lastModified = page.lastModified.addingTimeInterval(60)
        page.uuid = nil
        let written = page.plainTextUpdatedAt

        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        #expect(page.uuid != nil)
        #expect(page.plainText == "The last copy")
        // Still marked as out of date, so that a build which can read the data derives it again.
        #expect(page.plainTextUpdatedAt == written)
        // Whoever adds to the page's text adds to this, not to nothing.
        #expect(page.attributedText.string == "The last copy")
        #expect(PageCacheEntry(from: page).plainText == "The last copy")
    }

    @Test func theMirrorDerivedAtLaunchHasTheTablesInIt() async throws {
        let document = Fixtures.makeProject(texts: ["Intro"], in: context)
        let page = document.sortedPages[0]
        let text = NSMutableAttributedString(attributedString: page.attributedText)
        let table = try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: [["Bolts", "twelve"]])))
        text.append(InlineAttachments.attributedString(for: table, font: PageTextStyle.storageFont))
        page.attributedText = text
        TextExportCacheService.rebuildCache(for: document)
        let mirror = page.plainText
        page.plainText = "stale"
        page.plainTextUpdatedAt = nil

        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        #expect(mirror.contains("Bolts\ttwelve"))
        #expect(page.plainText == mirror)
    }

    // MARK: Identities

    @Test func twoDevicesGiveTheSameLibraryTheSameIdentities() async throws {
        let other = Fixtures.container()
        let here = try oldProject(from: .version16, texts: ["One", "Two", "Three"])
        let there = try oldProject(from: .version16, texts: ["One", "Two", "Three"], in: other.mainContext)
        // What the first device to be updated did meanwhile: read a page again, moved another, renamed the project. And iCloud cuts dates off.
        there.name = "Renamed"
        there.createdAt = Date(timeIntervalSinceReferenceDate: 790_000_000.2)
        let pages = there.sortedPages
        pages[0].createdAt = Date()
        pages[1].pageNumber = 3
        pages[2].pageNumber = 2

        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        await ProjectMaintenance.backfillIdentityAndPlainText(context: other.mainContext, syncEnabled: false)

        #expect(here.uuid != nil && here.uuid == there.uuid)
        func byName(_ document: Document) -> [String?: UUID?] { Dictionary(uniqueKeysWithValues: document.unwrappedPages.map { ($0.originalFileName, $0.uuid) }) }
        #expect(byName(here) == byName(there))
        #expect(Set(here.unwrappedPages.compactMap(\.uuid)).count == 3)
    }

    @Test func pagesOfAPartialProjectWaitForTheirIdentities() async throws {
        // Two PDFs in one project, so "Page 1" is there twice. One device has the whole project, the other gets its pages one at a time, the later one first.
        let other = Fixtures.container()
        let here = try oldProject(from: .version16, texts: ["One", "Two"])
        let there = try oldProject(from: .version16, texts: ["One", "Two"], in: other.mainContext)
        for page in here.unwrappedPages + there.unwrappedPages { page.originalFileName = "Page 1" }
        // Dates a second apart: the identity goes by whole seconds.
        for document in [here, there] { document.sortedPages[1].createdAt = Self.importDate.addingTimeInterval(1) }
        let late = there.sortedPages[0]
        late.document = nil
        try other.mainContext.save()

        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: true)
        await ProjectMaintenance.backfillIdentityAndPlainText(context: other.mainContext, syncEnabled: true)
        // It can be found by its words all the same.
        #expect(there.unwrappedPages.map(\.plainText) == ["Two"])
        #expect(there.unwrappedPages.map(\.uuid) == [nil])

        late.document = there
        try other.mainContext.save()
        await ProjectMaintenance.backfillIdentityAndPlainText(context: other.mainContext, syncEnabled: true)
        #expect(here.sortedPages.allSatisfy { $0.uuid != nil })
        #expect(here.sortedPages.map(\.uuid) == there.sortedPages.map(\.uuid))
    }

    @Test func noTwoRowsShareAnIdentity() async throws {
        // Two PDFs put into one project ("Page 1" twice), pages without a file name, and a second project made in the same second.
        let first = try oldProject(from: .version16, texts: ["a", "b", "c", "d", "e"])
        let second = try oldProject(from: .version16, texts: ["a"])
        let third = try oldProject(from: .version16, texts: ["a"])
        for (page, name) in zip(first.sortedPages, ["Page 1", "Page 1", "Page 1", nil, nil]) {
            page.originalFileName = name
            page.createdAt = Self.importDate
        }
        // One of them has an identity already, the very one that would come out for the others.
        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        first.sortedPages[1].uuid = nil
        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)

        let pages = [first, second, third].flatMap(\.unwrappedPages).compactMap(\.uuid)
        #expect(pages.count == 7 && Set(pages).count == 7)
        #expect(Set([first, second, third].compactMap(\.uuid)).count == 3)
    }

    @Test func anIdentityNeverChangesItsRule() async throws {
        // Written down, because a later version that works it out differently splits a shared library in two.
        let document = try oldProject(from: .version16, texts: ["One"])
        await ProjectMaintenance.backfillIdentityAndPlainText(context: context, syncEnabled: false)
        #expect(document.uuid?.uuidString == "E5C03317-F05D-8F6E-B5AC-734DD60540A4")
        #expect(document.unwrappedPages.first?.uuid?.uuidString == "5FDE2CDE-6A3E-8E2B-8A87-00F10E6C4E44")
    }

    // MARK: Text sizes between the systems

    /// "Heading" at 20.8 pt and "Body text of the page" at 13 pt, as each system writes it when it isn't told about text scaling.
    private nonisolated static func rtf(scaling: Int, heading: String, body: String) -> Data {
        Data(#"{\rtf1\ansi\ansicpg1252\cocoartf2900\cocoatextscaling\#(scaling)\cocoaplatform\#(scaling){\fonttbl\f0\fswiss\fcharset0 HelveticaNeue-Bold;\f1\fswiss\fcharset0 HelveticaNeue;}\#n{\colortbl;\red255\green255\blue255;}\#n\pard\f0\b\#(heading) \cf0 Heading\#n\f1\b0\#(body) \#\#nBody text of the page}"#.utf8)
    }

    @Test(arguments: [
        // Written by the Mac, and by iOS.
        rtf(scaling: 0, heading: #"\fs41\fsmilli20800"#, body: #"\fs26"#),
        rtf(scaling: 1, heading: #"\fs41\fsmilli20800"#, body: #"\fs26"#),
        // A Mac page saved again on iOS by a build that let the sizes be converted, and the other way round.
        rtf(scaling: 1, heading: #"\fs54\fsmilli27013"#, body: #"\fs33\fsmilli16883"#),
        rtf(scaling: 0, heading: #"\fs32\fsmilli16016"#, body: #"\fs20\fsmilli10010"#),
    ])
    func textHasTheSameSizeWhicheverSystemWroteIt(data: Data) throws {
        let text = RichTextArchiver.attributedString(from: data)
        let string = text.string as NSString
        func size(of word: String) throws -> CGFloat {
            let range = string.range(of: word)
            try #require(range.location != NSNotFound)
            return try #require(text.attribute(.font, at: range.location, effectiveRange: nil) as? PlatformFont).pointSize
        }
        #expect(try size(of: "Body") == PageTextStyle.storageFontSize)
        #expect(abs(try size(of: "Heading") - 20.8) < 0.05)
    }

    /// 10 and 17 pt are the sizes next to what a conversion leaves (10.01 and 16.88).
    @Test(arguments: [9, 9.75, 10, 10.5, 11, 12, 14, 16, 16.5, 17, 17.5, 18] as [CGFloat])
    func aPageMostlyInAnotherSizeKeepsIt(size: CGFloat) throws {
        let font = PageTextStyle.storageFont
        let text = NSMutableAttributedString(string: "Pasted from a word processor, most of the page. ", attributes: [.font: try #require(PlatformFont(name: PageTextStyle.storageFontName, size: size))])
        text.append(NSAttributedString(string: "Typed here.", attributes: [.font: font]))

        let once = try #require(RichTextArchiver.decodedText(from: RichTextArchiver.richTextData(from: text)))
        let twice = try #require(RichTextArchiver.decodedText(from: RichTextArchiver.richTextData(from: once)))
        for decoded in [once, twice] {
            let pasted = try #require(decoded.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont)
            let typed = try #require(decoded.attribute(.font, at: decoded.length - 1, effectiveRange: nil) as? PlatformFont)
            #expect(abs(pasted.pointSize - size) < 0.005)
            #expect(typed.pointSize == PageTextStyle.storageFontSize)
        }
    }

    @Test func storedTextIsMarkedAsStandardScaling() throws {
        let text = NSAttributedString(string: "Body", attributes: [.font: PageTextStyle.storageFont])
        let rtf = try #require(RichTextArchiver.rtfData(from: text).map { String(decoding: $0, as: UTF8.self) })
        #expect(rtf.contains(#"\cocoatextscaling0"#))
        #expect(rtf.contains(#"\fs26"#))
    }

    @Test func aPageThatIsAllHeadingStaysOne() throws {
        // 1.35 times the body size, close to the 1.3 between the systems.
        let heading = PageTextStyle.headingFont(level: 2, base: PageTextStyle.storageFont)
        let data = try #require(RichTextArchiver.rtfData(from: NSAttributedString(string: "Part Two", attributes: [.font: heading])))
        let font = RichTextArchiver.attributedString(from: data).attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont
        #expect(abs((font?.pointSize ?? 0) - heading.pointSize) < 0.05)
    }
}

@Suite("Page order and the state of the store")
struct PageOrderTests {
    let container = Fixtures.container()

    @Test func pagesWithTheSameNumberHaveOneOrderEverywhere() throws {
        let document = Fixtures.makeProject(texts: ["c", "a", "b", "d"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let ids = ["00000000-0000-0000-0000-00000000000B", "00000000-0000-0000-0000-00000000000A"].map { UUID(uuidString: $0) }
        pages[1].pageNumber = 9
        pages[1].uuid = ids[0]
        pages[2].pageNumber = 9
        pages[2].uuid = ids[1]
        pages[3].pageNumber = 2
        for order in [pages, pages.reversed(), [pages[2], pages[0], pages[3], pages[1]]] {
            #expect(order.inPageOrder().map(\.plainText) == ["c", "d", "b", "a"])
        }
        #expect(document.sortedPages.map(\.plainText) == ["c", "d", "b", "a"])

        // Without an identity, the older one first.
        pages[1].uuid = nil
        pages[2].uuid = nil
        pages[1].createdAt = Date(timeIntervalSinceReferenceDate: 1)
        pages[2].createdAt = Date(timeIntervalSinceReferenceDate: 2)
        #expect(pages.reversed().inPageOrder().map(\.plainText) == ["c", "d", "a", "b"])
    }

    @Test func aPageKeepsItsPrintedNumberWhileOthersAreMissing() throws {
        let document = Fixtures.makeProject(texts: ["one", "two", "three"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        PageNumbering.startNumbering(at: pages[0], style: .arabic, in: document)
        // The rest of a project that is on its way here: three pages have come, one of them page 150.
        document.totalPages = 200
        pages[2].pageNumber = 150

        #expect(document.pageLabels()[150].printedLabel == "150")
        #expect(document.pageLabels()[150].printedLabel == pages[2].printedPageLabel)
    }

    @Test func aFailedSaveIsNotedUntilOneWorks() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "saving-\(UUID().uuidString)")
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
        document.name = "Changed"
        #expect(!readOnly.mainContext.saveOrReport())
        #expect(StoreSaveStatus.shared.failure != nil)
        // The change is still there for the next attempt.
        #expect(document.name == "Changed" && readOnly.mainContext.hasChanges)

        #expect(container.mainContext.saveOrReport())
        #expect(StoreSaveStatus.shared.failure == nil)
    }

    @Test func aModelIsAskedForInTheStore() throws {
        let context = container.mainContext
        let unsaved = Document(name: "New")
        #expect(!unsaved.isLive && !unsaved.existsInStore)
        context.insert(unsaved)
        #expect(unsaved.isLive && unsaved.existsInStore)
        try context.save()
        #expect(unsaved.isLive && unsaved.existsInStore)

        // Deleted by somebody else: this context doesn't know yet.
        let id = unsaved.persistentModelID
        let elsewhere = ModelContext(container)
        let copy = try #require(try elsewhere.fetch(FetchDescriptor<Document>(predicate: #Predicate { $0.persistentModelID == id })).first)
        elsewhere.delete(copy)
        try elsewhere.save()
        #expect(!unsaved.existsInStore)

        let deletedHere = Fixtures.makeProject(texts: ["a"], in: context)
        context.delete(deletedHere)
        #expect(!deletedHere.isLive && !deletedHere.existsInStore)
    }
}
