//
//  ExportedPictureTests.swift
//  MultiScanTests
//
//  Illustrations in text that leaves the app: the RTFD has the pictures, and every form that can't hold one says where it was. And how the Digest finds a chapter title or the reader's place again.
//

import Foundation
import Testing
@testable import MultiScan

@Suite("Illustrations in exported text")
struct ExportedPictureTests {
    private let note = String(localized: "[Illustration]")
    private let font = PageTextStyle.storageFont

    /// A page of `pieces`, with an illustration between each two of them. `table` comes after the last.
    private func snapshot(_ pieces: [String], reminder: String = "", isDraft: Bool = false, table: [[String]]? = nil) throws -> TextExporter.PageSnapshot {
        let text = NSMutableAttributedString()
        var captures: [TextExporter.CaptureSnapshot] = []
        for (index, piece) in pieces.enumerated() {
            if index > 0 {
                let id = UUID()
                // Each in another shape: the system keeps two files with the same contents as one.
                let image = Fixtures.jpegData(Fixtures.scanImage(width: 60 + 20 * index, height: 40, columns: []))
                captures.append(TextExporter.CaptureSnapshot(id: id, imageData: image, isDraft: isDraft, reminder: reminder))
                text.append(InlineAttachments.attributedString(for: InlineAttachments.makeCaptureAttachment(captureID: id), font: font))
            }
            text.append(NSAttributedString(string: piece, attributes: [.font: font]))
        }
        if let table {
            let attachment = try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: table)))
            text.append(InlineAttachments.attributedString(for: attachment, font: font))
        }
        var snapshot = TextExporter.PageSnapshot(pageNumber: 1, fileName: nil, textData: RichTextArchiver.richTextData(from: text), wordCount: nil, charCount: nil)
        snapshot.captures = captures
        return snapshot
    }

    private func options(drafts: Bool = false) -> ExportOptions {
        var options = ExportOptions.simple(separatePages: false)
        options.includeCaptures = true
        options.includeDraftReminders = drafts
        return options
    }

    /// What the files of the pictures in an RTFD are called.
    private func fileNames(in rtfd: Data?) throws -> [String] {
        let data = try #require(rtfd)
        let text = try #require(RichTextArchiver.decodeRTFD(data))
        var names: [String] = []
        InlineAttachments.enumerateAttachments(in: text) { attachment, _ in
            if let name = attachment.fileWrapper?.preferredFilename { names.append(name) }
        }
        return names
    }

    @Test func everyFormShowsThePictureOrSaysThatThereWasOne() async throws {
        let result = await TextExporter.buildResult(from: [try snapshot(["Before\n", "\nAfter"])], options: options())
        #expect(result.plainText == "Before\n\(note)\nAfter")
        let rtf = try #require(RichTextArchiver.decodedText(from: result.rtfData))
        #expect(rtf.string == result.plainText)
        #expect(try fileNames(in: result.rtfdData).count == 1)
        // The preview has the picture itself.
        #expect(RichTextArchiver.containsAttachments(result.attributedText))
        #expect(!result.attributedText.string.contains(note))

        // A single page, and the Digest, go this way.
        let page = RichText(result.attributedText)
        #expect(page.plainText == result.plainText)
        #expect(RichTextArchiver.decodedText(from: page.rtfData)?.string == result.plainText)
        #expect(try fileNames(in: page.rtfdData).count == 1)
    }

    /// Share… is off for a text without words.
    @Test func aProjectOfIllustrationsAloneCanBeShared() async throws {
        let result = await TextExporter.buildResult(from: [try snapshot(["", ""])], options: options())
        #expect(result.plainText == note)
    }

    @Test func theDraftMarkerStaysBesideTheNote() async throws {
        let result = await TextExporter.buildResult(from: [try snapshot(["", ""], isDraft: true)], options: options(drafts: true))
        #expect(result.plainText.hasPrefix(note + " " + String(localized: "[Draft — rescan this illustration]")))
    }

    /// On the Mac the tables are attachments again for a moment while the plain text is made, and must not become notes.
    @Test func aTableBesideAPictureKeepsItsCells() async throws {
        let result = await TextExporter.buildResult(from: [try snapshot(["Before\n", "\n"], table: [["Name", "Qty"], ["Bolts", "12"]])], options: options())
        #expect(result.plainText.components(separatedBy: note).count == 2)
        #expect(result.plainText.contains("Name\tQty\nBolts\t12"))
        #expect(RichTextArchiver.decodedText(from: result.rtfData)?.string.contains("Bolts") == true)
    }

    @Test func textWithoutPicturesIsHandedBack() {
        let text = NSAttributedString(string: "Only words", attributes: [.font: font])
        #expect(RichText.notingPictures(in: text) === text)
    }

    @Test func aPicturesFileSaysWhatItIs() async throws {
        // With an accent, which has to survive the file format, and a character a file name can't have.
        let named = await TextExporter.buildResult(from: [try snapshot(["a ", " b ", " c"], reminder: "Ilustración en la página 3/4")], options: options())
        let names = try fileNames(in: named.rtfdData)
        #expect(names.count == 2 && Set(names).count == 2)
        for name in names {
            #expect(name.precomposedStringWithCanonicalMapping.hasPrefix("Ilustración en la página 3-4 "))
            #expect(name.hasSuffix(".jpg"))
        }

        let unnamed = await TextExporter.buildResult(from: [try snapshot(["a ", " b"])], options: options())
        #expect(try fileNames(in: unnamed.rtfdData).allSatisfy { $0.hasPrefix(String(localized: "Illustration")) })
    }
}

@Suite("Finding a place in the Digest")
struct DigestPlaceTests {
    private func digest(headings: Bool) async -> NSAttributedString {
        let texts: [(String, String?)] = [("It was a dark", "One"), ("and stormy night.", nil), ("The next day", "Two")]
        let pages = texts.enumerated().map { index, page -> TextExporter.PageSnapshot in
            var snapshot = TextExporter.PageSnapshot(pageNumber: index + 1, fileName: nil, textData: RichTextArchiver.richTextData(from: NSAttributedString(string: page.0, attributes: [.font: PageTextStyle.storageFont])), wordCount: nil, charCount: nil)
            snapshot.sectionTitle = page.1
            return snapshot
        }
        let content = await DigestComposer.content(from: pages, showsChapterHeadings: headings, showsPageMarkers: true)
        return await DigestComposer.typeset(content, typography: .default).attributedText
    }

    @Test func chapterTitlesAreFoundInOrder() async {
        let text = await digest(headings: true)
        let titles = DigestComposer.chapterTitles(in: text)
        // Without the line break after them.
        #expect(titles.map(\.text) == ["One", "Two"])
        #expect(titles.map { (text.string as NSString).substring(with: $0.range) } == ["One", "Two"])
        #if os(iOS)
        #expect(text.attribute(.accessibilityTextHeadingLevel, at: titles[1].range.location, effectiveRange: nil) as? Int == 1)
        #expect(text.attribute(.accessibilityTextHeadingLevel, at: titles[1].range.upperBound, effectiveRange: nil) == nil)
        #endif
        #expect(DigestComposer.chapterTitles(in: await digest(headings: false)).isEmpty)
    }

    @Test func theRotorGoesFromTitleToTitle() async {
        let titles = DigestComposer.chapterTitles(in: await digest(headings: true))
        func next(_ place: Int?, _ forward: Bool) -> String? { DigestComposer.chapterTitle(from: place, forward: forward, in: titles)?.text }
        #expect(next(nil, true) == "One")
        #expect(next(nil, false) == "Two")
        #expect(next(titles[0].range.location, true) == "Two")
        #expect(next(titles[1].range.location, true) == nil)
        #expect(next(titles[1].range.location, false) == "One")
        // From the text between them.
        #expect(next(titles[0].range.upperBound + 5, true) == "Two")
        #expect(next(titles[0].range.upperBound + 5, false) == "One")
    }

    @Test func theReadersPlaceIsKept() {
        let old = NSAttributedString(string: String(repeating: "a", count: 100))
        // Only the looks have changed.
        #expect(DigestComposer.place(of: 42, in: old, after: NSAttributedString(string: old.string, attributes: [.kern: 1])) == 42)
        // The words have: as far through the text as before, and never past its end.
        #expect(DigestComposer.place(of: 50, in: old, after: NSAttributedString(string: String(repeating: "b", count: 300))) == 150)
        #expect(DigestComposer.place(of: 100, in: old, after: NSAttributedString(string: "short")) == 5)
        #expect(DigestComposer.place(of: 3, in: NSAttributedString(), after: old) == 3)
    }
}
