//
//  ExportOutputTests.swift
//  MultiScanTests
//
//  What leaves the app, looked at the way another app gets it: tables at the edges of pages (export and Digest), the plain text, the fonts, and the files.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

/// Pages on the storage font. Each U+FFFC is a table, taken from `tables` in turn, or an illustration when there are none left.
private func snapshots(_ pages: [String], tables: [[[String]]] = []) throws -> [TextExporter.PageSnapshot] {
    let font = PageTextStyle.storageFont
    var remaining = tables[...]
    return try pages.enumerated().map { index, page in
        let text = NSMutableAttributedString()
        for (position, piece) in page.components(separatedBy: "\u{FFFC}").enumerated() {
            if position > 0 {
                let attachment = try remaining.popFirst().map { try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: $0))) }
                text.append(InlineAttachments.attributedString(for: attachment ?? InlineAttachments.makeCaptureAttachment(captureID: UUID()), font: font))
            }
            text.append(NSAttributedString(string: piece, attributes: [.font: font]))
        }
        return TextExporter.PageSnapshot(pageNumber: index + 1, fileName: nil, textData: RichTextArchiver.richTextData(from: text), wordCount: nil, charCount: nil)
    }
}

private let parts = [["Name", "Qty"], ["Bolts", "12"], ["Nuts", ""]]
private let prices = [["Item", "Price"], ["Saw", "9"]]

@Suite("Tables in exported text")
struct ExportedTableTests {
    #if os(macOS)
    /// The text of an RTF file as another app reads it, each table a U+FFFC, and the tables.
    private func read(_ rtf: Data?) throws -> (text: String, tables: [[[String]]]) {
        let data = try #require(rtf)
        let decoded = try #require(NSAttributedString(rtf: data, documentAttributes: nil))
        let collapsed = TextTableRendering.collapsingTables(in: decoded)
        var tables: [[[String]]] = []
        InlineAttachments.enumerateAttachments(in: collapsed) { attachment, _ in
            if case .table(let table) = InlineAttachments.kind(of: attachment) { tables.append(table.rows) }
        }
        return (collapsed.string, tables)
    }

    @Test(arguments: [
        // Pages that flow into each other, and the exported text.
        (["ends mid", "\u{FFFC}\nafter"], "ends mid\n\u{FFFC}\nafter"),
        (["ends.\n", "\u{FFFC}\nafter"], "ends.\n\u{FFFC}\nafter"),
        (["before\n\u{FFFC}", "next page"], "before\n\u{FFFC}\nnext page"),
        (["\u{FFFC}", "\u{FFFC}\nafter"], "\u{FFFC}\n\u{FFFC}\nafter"),
        // As Remove Line Breaks leaves it on iPhone and iPad.
        (["text \u{FFFC} text"], "text \n\u{FFFC}\n text"),
    ])
    func aTableKeepsAllItsCells(pages: [String], text: String) async throws {
        let used = Array([parts, prices].prefix(pages.joined().count { $0 == "\u{FFFC}" }))
        let result = await TextExporter.buildResult(from: try snapshots(pages, tables: used), options: .simple(separatePages: false))
        let exported = try read(result.rtfData)
        #expect(exported.text == text)
        #expect(exported.tables == used)
    }

    @Test(arguments: [false, true])
    func theSharedDigestKeepsAllCells(markers: Bool) async throws {
        let pages = try snapshots(["Before\n\u{FFFC}", "in between", "\u{FFFC}\nafter"], tables: [parts, prices])
        let content = await DigestComposer.content(from: pages, showsChapterHeadings: true, showsPageMarkers: markers)
        let digest = await DigestComposer.typeset(content, typography: .default)
        let shared = await DigestComposer.shareable(digest, captures: [], typography: .default, suggestedName: "Digest")
        let exported = try read(shared.rtfData)
        #expect(exported.tables == [parts, prices])
        #expect(exported.text == (markers ? "⟨1⟩ Before\n\u{FFFC}\n⟨2⟩ in between\n⟨3⟩\n\u{FFFC}\nafter" : "Before\n\u{FFFC}\nin between\n\u{FFFC}\nafter"))
        #expect(shared.plainText.contains("\nName\tQty\nBolts\t12\nNuts\t\n"))
    }
    #endif

    /// The same on every system, although the Mac's tables are native ones by then.
    @Test func plainTextHasOneLineForEachRow() async throws {
        let result = await TextExporter.buildResult(from: try snapshots(["ends mid", "\u{FFFC}\nafter"], tables: [parts]), options: .simple(separatePages: false))
        #expect(result.plainText == "ends mid\n\nName\tQty\nBolts\t12\nNuts\t\n\nafter")
        // What is copied or shared of a single page goes this way.
        #expect(RichText(result.attributedText).plainText == result.plainText)
    }

    @Test func aChapterHeadingStillHasItsBlankLine() async throws {
        var pages = try snapshots(["ends mid", "\u{FFFC}"], tables: [parts])
        pages[1].sectionTitle = "Chapter Two"
        var options = ExportOptions.simple(separatePages: false)
        options.includeChapterHeadings = true
        let result = await TextExporter.buildResult(from: pages, options: options)
        #expect(result.plainText.hasPrefix("ends mid \n\nChapter Two\n\nName\tQty\n"))
    }

    /// In the Digest's own window too, where they are still attachments.
    @Test func tablesAndIllustrationsHaveALineToThemselvesInTheDigest() async throws {
        let pages = try snapshots(["A \u{FFFC}", "b", "\u{FFFC}", "c", "d"], tables: [parts])
        let plain = await DigestComposer.content(from: pages, showsChapterHeadings: true, showsPageMarkers: false).attributedText.string
        #expect(plain == "A \u{FFFC}\nb\n\u{FFFC}\nc d")
        let marked = await DigestComposer.content(from: pages, showsChapterHeadings: true, showsPageMarkers: true).attributedText.string
        #expect(marked == "⟨1⟩ A \u{FFFC}\n⟨2⟩ b\n⟨3⟩\n\u{FFFC}\n⟨4⟩ c ⟨5⟩ d")
    }
}

@Suite("Exported fonts, files and settings")
struct ExportOutputTests {
    @Test(arguments: [(DigestFontChoice.serif, "Georgia"), (.system, "HelveticaNeue"), (.palatino, "Palatino")])
    func theSharedDigestNamesAFontOtherAppsHave(choice: DigestFontChoice, name: String) async throws {
        var pages = try snapshots(["Some text"])
        pages[0].sectionTitle = "One"
        var typography = DigestTypography.default
        typography.font = choice
        typography.theme = .night
        let content = await DigestComposer.content(from: pages, showsChapterHeadings: true, showsPageMarkers: true)
        let digest = await DigestComposer.typeset(content, typography: typography)
        let shared = await DigestComposer.shareable(digest, captures: [], typography: typography, suggestedName: "Digest")

        let rtf = try #require(shared.rtfData)
        #expect(!String(decoding: rtf, as: UTF8.self).contains(" ."))
        let text = try #require(RichTextArchiver.decodeRTF(rtf))
        let string = text.string as NSString
        func font(at needle: String) throws -> PlatformFont {
            try #require(text.attribute(.font, at: string.range(of: needle).location, effectiveRange: nil) as? PlatformFont)
        }
        #expect(try font(at: "Some").fontName.hasPrefix(name))
        #expect(try font(at: "Some").pointSize == 18)
        // The heading is still one.
        #expect(try font(at: "One").isBold)
        #expect(abs(try font(at: "One").pointSize - 18 * 1.6) < 0.1)
        // And the night's pale color stays behind.
        #expect(digest.attributedText.attribute(.foregroundColor, at: 0, effectiveRange: nil) != nil)
        #expect(!String(decoding: rtf, as: UTF8.self).contains("\\red217"))
    }

    @Test func aCancelledExportStops() async throws {
        let pages = try snapshots(["one", "two"])
        let projects = [TextExporter.ProjectInput(name: "A", snapshots: pages), TextExporter.ProjectInput(name: "B", snapshots: pages)]
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let one = await TextExporter.buildResult(from: pages, options: .simple(separatePages: false))
            let files = await TextExporter.buildResults(from: projects, options: .simple(separatePages: false), combined: false)
            let combined = await TextExporter.buildResults(from: projects, options: .simple(separatePages: false), combined: true)
            return (one.plainText, files.count, combined.count)
        }
        let (text, files, combined) = await task.value
        #expect(text.isEmpty)
        #expect(files == 0)
        #expect(combined == 0)
    }

    @Test func aFileIsNeverHidden() {
        #expect(RichText.fileBaseName(for: ".NET Notes") == "NET Notes")
        #expect(RichText.fileBaseName(for: " . ..Notes v2.0") == "Notes v2.0")
        #expect(!RichText.fileBaseName(for: "...").isEmpty)
        #expect(!RichText.fileBaseName(for: "...").hasPrefix("."))
    }

    @Test func pagesThatHaveNotBeenReadAreCounted() throws {
        let container = Fixtures.container()
        let document = Fixtures.makeProject(texts: ["A", "", "C", ""], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        pages[1].recognitionState = .pending
        pages[3].recognitionState = .empty
        try container.mainContext.save()
        let other = Fixtures.makeProject(texts: ["D"], in: container.mainContext)
        other.unwrappedPages.first?.recognitionState = .pending

        #expect(ExportPanelView.unreadPageCount(in: [document], only: nil) == 1)
        #expect(ExportPanelView.unreadPageCount(in: [document, other], only: nil) == 2)
        #expect(ExportPanelView.unreadPageCount(in: [document], only: [pages[0].persistentModelID, pages[1].persistentModelID]) == 1)
        #expect(ExportPanelView.unreadPageCount(in: [document], only: [pages[0].persistentModelID]) == 0)
    }

    @Test func filesAreWrittenAllOrNone() throws {
        let name = "Written \(UUID().uuidString)"
        let good = RichText(NSAttributedString(string: "Text", attributes: [.font: PageTextStyle.storageFont]), suggestedName: name)
        let unwritable = RichText(rtfData: nil, plainText: "Text", suggestedName: name)

        let urls = try ExportFile.write([good, good])
        defer { urls.forEach(ExportFile.remove) }
        #expect(urls.map(\.lastPathComponent) == ["\(name).rtf", "\(name).rtf"])
        #expect(Set(urls).count == 2)
        urls.forEach(ExportFile.remove)

        #expect(throws: RichTextExportError.self) { try ExportFile.write([good, unwritable]) }
        // The one that could be written doesn't stay behind.
        let temporary = FileManager.default.temporaryDirectory
        let left = try FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil).filter {
            FileManager.default.fileExists(atPath: $0.appending(path: "\(name).rtf").path(percentEncoded: false))
        }
        #expect(left.isEmpty)
    }

    @Test func theDigestsTypographyIsKept() throws {
        let defaults = Fixtures.defaults("digestTypography")
        #expect(DigestSettings(defaults: defaults).typography == .default)
        // As earlier builds wrote it.
        defaults.set(Data(#"{"theme":"night","font":"palatino","fontSize":21,"kerning":0.5,"lineSpacing":1.6,"showsChapterHeadings":false,"showsPageMarkers":true}"#.utf8), forKey: "digestTypography")
        let settings = DigestSettings(defaults: defaults)
        var expected = DigestTypography(theme: .night, font: .palatino, fontSize: 21, kerning: 0.5, lineSpacing: 1.6, showsChapterHeadings: false, showsPageMarkers: true)
        #expect(settings.typography == expected)
        settings.fontSize = 24
        expected.fontSize = 24
        #expect(DigestSettings(defaults: defaults).typography == expected)
    }
}
