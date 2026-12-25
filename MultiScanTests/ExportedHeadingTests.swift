//
//  ExportedHeadingTests.swift
//  MultiScanTests
//
//  Headings in the files that leave the app: they are headings by structure, everything else in the file is as the system writes it, and when the structure can't be added the file is the system's own.
//

import Foundation
import Testing
@testable import MultiScan
#if os(macOS)
import AppKit
#else
import UIKit
#endif

private let font = PageTextStyle.storageFont

private func body(_ string: String) -> NSMutableAttributedString {
    NSMutableAttributedString(string: string, attributes: [.font: font])
}

private func large(_ string: String, level: Int = 2) -> NSAttributedString {
    NSAttributedString(string: string, attributes: [.font: PageTextStyle.headingFont(level: level, base: font)])
}

/// A heading marked for the file, as the exporter makes one.
private func heading(_ title: String, level: Int = 2) -> NSAttributedString {
    let text = NSMutableAttributedString(attributedString: large(title + "\n"))
    text.addAttribute(ExportedHeadings.levelAttribute, value: level, range: NSRange(location: 0, length: text.length))
    return text
}

private func joined(_ pieces: NSAttributedString...) -> NSMutableAttributedString {
    let text = NSMutableAttributedString()
    pieces.forEach(text.append)
    return text
}

/// A stretch of an RTF file between one `\pard` and the next.
private struct Block: Equatable {
    /// As the file has it: 0 is the first. `nil` for text that isn't a heading.
    let outlineLevel: Int?
    let text: String
}

/// The body of an RTF file, block by block, each read by itself. Also checks that every heading has its style.
private func blocks(of rtf: Data?) throws -> [Block] {
    let file = String(decoding: try #require(rtf), as: UTF8.self)
    var parts = file.components(separatedBy: "\n\\pard")
    let header = parts.removeFirst()
    return try parts.enumerated().map { index, part in
        // The last one has the end of the file already. (The line break belongs to the backslash before it.)
        let single = header + "\n\\pard" + part + (index == parts.count - 1 ? "" : "\n}")
        let text = try #require(RichTextArchiver.decodeRTF(Data(single.utf8))).string
        guard let level = part.firstMatch(of: /^[^\n]*\\s([0-9])\\outlinelevel([0-9])/) else {
            #expect(!part.contains(/(?:^|[^\\])\\outlinelevel/))
            return Block(outlineLevel: nil, text: text)
        }
        let number = try #require(Int(level.output.2))
        #expect(Int(level.output.1) == number + 1)
        #expect(header.contains("{\\s\(number + 1)\\outlinelevel\(number)\\sbasedon0\\snext0 heading \(number + 1);}"))
        return Block(outlineLevel: number, text: text)
    }
}

private func headings(in rtf: Data?) throws -> [Block] {
    try blocks(of: rtf).filter { $0.outlineLevel != nil }.map { Block(outlineLevel: $0.outlineLevel, text: $0.text.trimmingCharacters(in: .newlines)) }
}

/// The RTF inside a flattened RTFD.
private func textFile(of rtfd: Data?) throws -> Data {
    let data = try #require(rtfd)
    let package = try #require(FileWrapper(serializedRepresentation: data))
    return try #require(package.fileWrappers?["TXT.rtf"]?.regularFileContents)
}

/// A tab stop of `ExportedHeadings` that is still in the file. (One in a page's words has two backslashes.)
private func hasTabStopLeft(_ rtf: Data) -> Bool {
    String(decoding: rtf, as: UTF8.self).contains(/(?:^|[^\\])\\tx[0-9]{6,}/)
}

/// Whether two files read the same: the words and everything about how they look.
private func readTheSame(_ one: Data?, _ other: Data?) throws -> Bool {
    let texts = try [one, other].map { data in
        let data = try #require(data)
        return try #require(RichTextArchiver.decodeRTF(data))
    }
    return texts[0].isEqual(to: texts[1])
}

private func snapshot(_ number: Int, _ text: NSAttributedString, chapter: String? = nil) -> TextExporter.PageSnapshot {
    var snapshot = TextExporter.PageSnapshot(pageNumber: number, fileName: nil, textData: RichTextArchiver.richTextData(from: text), wordCount: nil, charCount: nil)
    snapshot.sectionTitle = chapter
    return snapshot
}

private func isMarked(_ text: NSAttributedString) -> Bool {
    var found = false
    text.enumerateAttribute(ExportedHeadings.levelAttribute, in: NSRange(location: 0, length: text.length)) { value, _, _ in
        if value != nil { found = true }
    }
    return found
}

@Suite("Headings in exported files")
struct ExportedHeadingTests {
    /// Two projects, with chapters, headings in the pages, and a draft illustration.
    private func export() async throws -> TextExportResult {
        let id = UUID()
        let picture = body("A picture:\n")
        picture.append(InlineAttachments.attributedString(for: InlineAttachments.makeCaptureAttachment(captureID: id), font: font))
        var last = snapshot(2, picture, chapter: "Capítulo 2: {日本} \\ 🎉")
        last.captures = [TextExporter.CaptureSnapshot(id: id, imageData: Fixtures.jpegData(Fixtures.scanImage(width: 80, height: 40, columns: [])), isDraft: true, reminder: "Illustration on page 2")]
        let first = snapshot(1, joined(body("Some text.\n"), large("A part of it"), body("\nMore text.\n")), chapter: "Chapter 1")

        var options = ExportOptions.simple(separatePages: false)
        options.includeCaptures = true
        options.includeDraftReminders = true
        let projects = [TextExporter.ProjectInput(name: "Book", snapshots: [first, last]), TextExporter.ProjectInput(name: "Ledger", snapshots: [snapshot(1, body("Only text"))])]
        let results = await TextExporter.buildResults(from: projects, options: options, combined: true)
        return try #require(results.first)
    }

    @Test func eachHeadingHasItsLevelInBothFiles() async throws {
        let result = try await export()
        let expected = [
            Block(outlineLevel: 0, text: "Book"),
            Block(outlineLevel: 1, text: "Chapter 1"),
            Block(outlineLevel: 2, text: "A part of it"),
            Block(outlineLevel: 1, text: "Capítulo 2: {日本} \\ 🎉"),
            Block(outlineLevel: 1, text: String(localized: "Illustrations to rescan")),
            Block(outlineLevel: 0, text: "Ledger"),
        ]
        let rtf = try #require(result.rtfData)
        let inRTFD = try textFile(of: result.rtfdData)
        #expect(try headings(in: rtf) == expected)
        #expect(try headings(in: inRTFD) == expected)
        #expect(!hasTabStopLeft(rtf))
        #expect(!hasTabStopLeft(inRTFD))
        // The picture is still there.
        let package = try #require(result.rtfdData)
        #expect(RichTextArchiver.isRTFD(package))
        let rtfd = try #require(RichTextArchiver.decodeRTFD(package))
        #expect(rtfd.string == result.attributedText.string)
        #expect(RichTextArchiver.containsAttachments(rtfd))
    }

    @Test func theFileReadsAndLooksAsBefore() async throws {
        let result = try await export()
        // The preview has the same text without the marks, so this is the file the system makes of it.
        #expect(!isMarked(result.attributedText))
        let before = RichTextArchiver.rtfData(from: RichText.notingPictures(in: result.attributedText))
        #expect(result.rtfData != before)
        #expect(try readTheSame(result.rtfData, before))
        #expect(RichTextArchiver.decodedText(from: result.rtfData)?.string == result.plainText)
    }

    /// Without `\pard` after it, everything that follows a heading would be one.
    @Test func theTextAfterAHeadingIsNotOne() throws {
        let text = joined(body("Before\n"), heading("One"), heading("Two"), heading("Three", level: 3), body("After\nand on\n"), heading("Last"))
        #expect(try blocks(of: ExportedHeadings.rtfData(from: text)) == [
            Block(outlineLevel: nil, text: "Before\n"),
            Block(outlineLevel: 1, text: "One\n"),
            Block(outlineLevel: 1, text: "Two\n"),
            Block(outlineLevel: 2, text: "Three\n"),
            Block(outlineLevel: nil, text: "After\nand on\n"),
            Block(outlineLevel: 1, text: "Last\n"),
        ])
    }

    @Test(arguments: [
        "Capítulo “uno”", "日本語 🎉", "{braces} and \\pard\\tx2000000 \\outlinelevel0", "}{", "\\", "tab\there", "line\u{2028}two", "\\tx2000000",
    ])
    func anyTitleWorks(title: String) throws {
        let text = joined(body("Before \\tx2000000\n"), heading(title), body("After"))
        let rtf = try #require(ExportedHeadings.rtfData(from: text))
        #expect(try headings(in: rtf) == [Block(outlineLevel: 1, text: title)])
        #expect(!hasTabStopLeft(rtf))
        #expect(RichTextArchiver.decodeRTF(rtf)?.string == text.string)
        #expect(try readTheSame(rtf, RichTextArchiver.rtfData(from: text)))
    }

    @Test func aTitleOnTwoLinesIsTwoHeadings() throws {
        let rtf = ExportedHeadings.rtfData(from: joined(heading("One\n\nTwo"), body("After")))
        #expect(try headings(in: rtf).map(\.text) == ["One", "Two"])
    }

    @Test func aHeadingCanEndTheText() throws {
        let text = joined(body("Before\n"), large("The end"))
        ExportedHeadings.markPageHeadings(in: text, bodySize: 13)
        let rtf = ExportedHeadings.rtfData(from: text)
        #expect(try headings(in: rtf) == [Block(outlineLevel: 2, text: "The end")])
        #expect(try readTheSame(rtf, RichTextArchiver.rtfData(from: text)))
    }

    /// The table's cells must not belong to the heading.
    @Test func aTableCanFollowAHeading() async throws {
        let table = try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: [["Name", "Qty"], ["Bolts", "12"]])))
        let page = joined(InlineAttachments.attributedString(for: table, font: font), body("\nAfter"))
        let result = await TextExporter.buildResult(from: [snapshot(1, page, chapter: "Parts")], options: .simple(separatePages: false))
        #expect(try headings(in: result.rtfData) == [Block(outlineLevel: 1, text: "Parts")])
        #expect(result.plainText.contains("Name\tQty\nBolts\t12"))
        #expect(RichTextArchiver.decodedText(from: result.rtfData)?.string == RichTextArchiver.decodedText(from: RichTextArchiver.rtfData(from: result.attributedText))?.string)
        #if os(macOS)
        let decoded = try #require(RichTextArchiver.decodedText(from: result.rtfData))
        var tables: [[[String]]] = []
        InlineAttachments.enumerateAttachments(in: TextTableRendering.collapsingTables(in: decoded)) { attachment, _ in
            if case .table(let table) = InlineAttachments.kind(of: attachment) { tables.append(table.rows) }
        }
        #expect(tables == [[["Name", "Qty"], ["Bolts", "12"]]])
        #endif
    }

    // MARK: When it can't be done

    @Test func theFileIsTheSystemsWhenItDoesNotAddUp() {
        // A tab stop where only the headings' are.
        let style = NSMutableParagraphStyle()
        style.addTabStop(NSTextTab(textAlignment: .natural, location: 100_000, options: [:]))
        let text = joined(heading("One"), body("After"))
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: text.length - 5, length: 5))
        #expect(ExportedHeadings.rtfData(from: text) == RichTextArchiver.rtfData(from: text))
    }

    @Test func textWithoutHeadingsIsLeftToTheSystem() {
        let text = joined(body("Only text\n"), heading("  "), body("more"))
        #expect(ExportedHeadings.rtfData(from: text) == RichTextArchiver.rtfData(from: text))
    }

    @Test func onlyTheExpectedTabStopsAreReplaced() throws {
        func rtf(_ body: String) -> Data { Data((#"{\rtf1\ansi{\colortbl;}"# + "\n" + body + "}").utf8) }
        let good = rtf("\\pard\\tx560\\tx2000000\nOne\\\n\\pard\\tx560\\tx2000020\nTwo")
        #expect(ExportedHeadings.replacingTabStops(in: good, with: [1, 2]) == Data(("""
            {\\rtf1\\ansi{\\colortbl;}
            {\\stylesheet{\\snext0 Normal;}{\\s1\\outlinelevel0\\sbasedon0\\snext0 heading 1;}{\\s2\\outlinelevel1\\sbasedon0\\snext0 heading 2;}}
            \\pard\\tx560\\s1\\outlinelevel0
            One\\
            \\pard\\tx560\\s2\\outlinelevel1
            Two}
            """).utf8))
        // One too few, one too many, the wrong order, and no place for the styles.
        #expect(ExportedHeadings.replacingTabStops(in: good, with: [1]) == nil)
        #expect(ExportedHeadings.replacingTabStops(in: good, with: [1, 2, 2]) == nil)
        #expect(ExportedHeadings.replacingTabStops(in: rtf("\\pard\\tx2000020\nOne\\\n\\pard\\tx2000000\nTwo"), with: [1, 2]) == nil)
        #expect(ExportedHeadings.replacingTabStops(in: Data("{\\rtf1 \\pard\\tx2000000\nOne}".utf8), with: [1]) == nil)
    }

    // MARK: Headings in the pages

    @Test func onlyWholeParagraphsAreHeadingsInAPage() throws {
        let italic = NSAttributedString(string: "Beagle", attributes: [.font: PageTextStyle.headingFont(level: 2, base: font).applyingTraits(bold: true, italic: true)])
        let bold = NSAttributedString(string: "Only bold\n", attributes: [.font: font.applyingTraits(bold: true, italic: false)])
        let text = joined(
            large("The "), italic, large(" at sea"), body("\n"),
            bold,
            // As two pages are joined.
            body("ends mid "), large("Joined"), body("\n"),
            large("Runs on"), body(" into text\n"),
            large("Small", level: 3), body("\n"),
            large(" \n"),
            body("End")
        )
        ExportedHeadings.markPageHeadings(in: text, bodySize: 13)
        #expect(try headings(in: ExportedHeadings.rtfData(from: text)).map(\.text) == ["The Beagle at sea", "Small"])
    }

    @Test func aChapterKeepsItsLevelBesideThePagesHeadings() async throws {
        let result = await TextExporter.buildResult(from: [snapshot(1, joined(large("Chapter 1", level: 1), body("\nText")), chapter: "Chapter 1")], options: .simple(separatePages: false))
        #expect(try headings(in: result.rtfData).map(\.outlineLevel) == [1, 2])
    }

    @Test func theSharedDigestHasThem() async throws {
        var typography = DigestTypography.default
        typography.fontSize = 24
        let pages = [snapshot(1, joined(body("Text.\n"), large("A part"), body("\nMore")), chapter: "One"), snapshot(2, body("The end"), chapter: "Two")]
        let content = await DigestComposer.content(from: pages, showsChapterHeadings: true, showsPageMarkers: false)
        let digest = await DigestComposer.typeset(content, typography: typography)
        let shared = await DigestComposer.shareable(digest, captures: [], typography: typography, suggestedName: "Digest")
        #expect(try headings(in: shared.rtfData) == [
            Block(outlineLevel: 1, text: "One"),
            Block(outlineLevel: 2, text: "A part"),
            Block(outlineLevel: 1, text: "Two"),
        ])
    }

    @Test func aSharedPageHasThem() throws {
        let container = Fixtures.container()
        let document = Fixtures.makeProject(texts: ["Text"], in: container.mainContext)
        let page = document.sortedPages[0]
        page.attributedText = joined(large("A part"), body("\nMore"))
        let shared = RichText(TextExporter.exportableText(for: page))
        #expect(try headings(in: shared.rtfData) == [Block(outlineLevel: 2, text: "A part")])
        #expect(shared.plainText == "A part\nMore")
        // What is stored has nothing of it.
        #expect(!isMarked(page.attributedText))
        let stored = try #require(page.richTextData)
        #expect(!String(decoding: stored, as: UTF8.self).contains("outlinelevel"))
    }
}
