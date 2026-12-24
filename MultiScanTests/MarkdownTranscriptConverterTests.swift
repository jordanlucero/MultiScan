//
//  MarkdownTranscriptConverterTests.swift
//  MultiScanTests
//

import Foundation
import Testing
@testable import MultiScan

@Suite("Markdown transcript converter")
struct MarkdownTranscriptConverterTests {
    @Test func headingsBecomeBoldScaledFonts() throws {
        let text = MarkdownTranscriptConverter.attributedString(fromMarkdown: "# Title\n\nBody text here.")
        #expect(text.string == "Title\nBody text here.")
        let heading = try #require(text.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont)
        let body = try #require(text.attribute(.font, at: 6, effectiveRange: nil) as? PlatformFont)
        #expect(heading.isBold)
        #expect(heading.pointSize > body.pointSize)
        #expect(body.fontName.hasPrefix("HelveticaNeue"))
        #expect(body.pointSize == PageTextStyle.storageFontSize)
    }

    @Test func inlineEmphasisMapsToTraits() throws {
        let text = MarkdownTranscriptConverter.attributedString(fromMarkdown: "Some **bold** and *italic* words.")
        #expect(text.string == "Some bold and italic words.")
        let bold = try #require(text.attribute(.font, at: 5, effectiveRange: nil) as? PlatformFont)
        let italic = try #require(text.attribute(.font, at: 14, effectiveRange: nil) as? PlatformFont)
        #expect(bold.isBold && !bold.isItalic)
        #expect(italic.isItalic && !italic.isBold)
    }

    @Test func listsKeepTheirMarkers() {
        let text = MarkdownTranscriptConverter.attributedString(fromMarkdown: "- one\n- two\n\n1. first\n2. second")
        #expect(text.string == "• one\n• two\n1. first\n2. second")
    }

    @Test func tablesBecomeAttachments() throws {
        let markdown = "Intro\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |\n\nOutro"
        let text = MarkdownTranscriptConverter.attributedString(fromMarkdown: markdown)
        var tables: [TextTableModel] = []
        InlineAttachments.enumerateAttachments(in: text) { attachment, _ in
            if case .table(let table) = InlineAttachments.kind(of: attachment) { tables.append(table) }
        }
        let table = try #require(tables.first)
        #expect(table.columnCount == 2)
        #expect(table.rows.first == ["A", "B"])
        #expect(table.rows.last == ["3", "4"])
        #expect(text.string.hasPrefix("Intro\n"))
        #expect(text.string.hasSuffix("Outro"))
        #expect(InlineAttachments.searchablePlainText(of: text).contains("1\t2"))
    }

    @Test func fencedAnswersAreUnwrappedAndGarbageSurvives() {
        let fenced = "```markdown\n# Hi\n```"
        #expect(MarkdownTranscriptConverter.stripOuterCodeFence(fenced) == "# Hi")
        let text = MarkdownTranscriptConverter.attributedString(fromMarkdown: fenced)
        #expect(text.string == "Hi")
        #expect(MarkdownTranscriptConverter.attributedString(fromMarkdown: "   \n").length == 0)
        // Unbalanced emphasis still yields text, never an empty page.
        #expect(!MarkdownTranscriptConverter.attributedString(fromMarkdown: "**unterminated").string.isEmpty)
    }

    // MARK: What the parser would change or drop

    private func string(_ markdown: String) -> String {
        MarkdownTranscriptConverter.attributedString(fromMarkdown: markdown).string
    }

    private func table(_ markdown: String) throws -> TextTableModel {
        var tables: [TextTableModel] = []
        InlineAttachments.enumerateAttachments(in: MarkdownTranscriptConverter.attributedString(fromMarkdown: markdown)) { attachment, _ in
            if case .table(let table) = InlineAttachments.kind(of: attachment) { tables.append(table) }
        }
        return try #require(tables.first)
    }

    @Test func listNumbersAreTheOnesThatWereWritten() {
        // The parser counts up from the first number.
        #expect(string("1. 42\n3. 17\n5. 9\n7. 112") == "1. 42\n3. 17\n5. 9\n7. 112")
        #expect(string("12. Smith\n\n14. Jones\n\n    more of Jones\n\n18. é, Brown") == "12. Smith\n14. Jones\nmore of Jones\n18. é, Brown")
        #expect(string("1) a\n3) b") == "1) a\n3) b")
        #expect(string("2. **Bold**\n5. *Italic*") == "2. Bold\n5. Italic")
        #expect(string("> 3. quoted\n> 5. quoted") == "3. quoted\n5. quoted")
        #expect(string("- item\n  2. inner\n  4. inner") == "• item\n2. inner\n4. inner")
        #expect(string("a\r\n\r\n1. b\r\n3. c") == "a\n1. b\n3. c")
    }

    @Test func aListNumberIsNotLostToWhatFollowsIt() {
        // A footnote that begins with a year is a list inside a list.
        #expect(string("3. 1984. A novel\n4. - text\n\n   more") == "3. 1984. A novel\n4. • text\nmore")
        #expect(string("2. # Heading\n4. # Heading") == "2. Heading\n4. Heading")
        // An item with nothing in it — an unanswered question, or a printed page number by itself.
        #expect(string("1. a\n2.\n4. b") == "1. a\n2.\n4. b")
        #expect(string("12.") == "12.")
        // The same with a space after the number, which is how a model writes the blank lines of a form.
        #expect(string("1. Smith\n2. \n3. Jones") == "1. Smith\n2.\n3. Jones")
        #expect(string("Name the parts:\n\n1. \n2) \n3. ") == "Name the parts:\n1.\n2)\n3.")
        #expect(string("- 2. \n- 4. b") == "• 2.\n• 4. b")
    }

    @Test func cellsBeyondTheHeadersLastAreKept() throws {
        let short = try table("| A | B |\n|---|---|\n| 1 | 2 |\n| 3 | 4 | 5 |")
        #expect(short.rows == [["A", "B", ""], ["1", "2", ""], ["3", "4", "5"]])
        #expect(try table("A | B\n--- | ---\n1 | 2 | 3 | 4").rows == [["A", "B", "", ""], ["1", "2", "3", "4"]])
        // An escaped pipe is part of its cell and makes no column.
        #expect(try table("| A | B |\n|---|---|\n| 1 | x\\|y |").rows == [["A", "B"], ["1", "x|y"]])
    }

    @Test func linesThatReadAsLinkDefinitionsAreKept() {
        #expect(string("A note[1].\n\n[1]: Smith\n[^2]: Ibid.") == "A note[1].\n[1]: Smith\n[^2]: Ibid.")
        #expect(string("- [3]: Jones") == "• [3]: Jones")
    }

    @Test func codeIsLeftAsItIs() {
        let code = "[1]: code\n1.\n<br>\n| a |\n|---|\n| b | c |"
        #expect(string("Listing\n\n```\n\(code)\n```\n\nEnd").contains(code))
        #expect(string("Listing\n\n~~~\n```\n\(code)\n~~~\n\n[2]: after").contains(code))
        #expect(string("Listing\n\n~~~\n```\n\(code)\n~~~\n\n[2]: after").hasSuffix("[2]: after"))
        #expect(string("The `<br>` tag") == "The <br> tag")
        #expect(string("Listing\n\n    5.\n    [1]: code").hasSuffix("5.\n[1]: code\n"))
    }

    @Test func rawHTMLIsLeftAsItIs() {
        for html in ["<center>\nCHAPTER\n5.\n</center>", "<div>\n12.\n[1]: Smith\n</div>", "<table>\n<tr><td>\n1.\n</td></tr>\n</table>"] {
            #expect(string(html).hasPrefix(html))
            #expect(string("Before\n\n" + html + "\n\n2. after").contains(html))
        }
    }

    @Test func htmlTagsBecomeWhatTheyMean() throws {
        #expect(string("H<sub>2</sub>O<br>next line") == "H₂O\nnext line")
        // Not 103.
        #expect(string("10<sup>3</sup>, 1<sup>st</sup>, note<sup>[4]</sup>") == "10³, 1st, note[4]")
        // Nothing Unicode has a raised form of, a tag of another kind, a tag without its other half: text.
        #expect(string("x<sup>Q</sup> <kbd>K</kbd> <b>open") == "x<sup>Q</sup> <kbd>K</kbd> <b>open")
        #expect(string("one<br>\ntwo\n\n<br>\nthree **four**") == "one\ntwo\nthree four")
        // At the end of a paragraph, an item or the page a break adds no empty line; inside a pair of tags it still breaks the line.
        #expect(string("7. Seven<br>\n8. Eight") == "7. Seven\n8. Eight")
        #expect(string("Verse one<br>\n\nVerse two<br>") == "Verse one\nVerse two")
        #expect(string("<b>one<br></b>two<br>three\n\n<i>four<br></i>\nfive<b><br></b>") == "one\ntwo\nthree\nfour\nfive")

        let bold = MarkdownTranscriptConverter.attributedString(fromMarkdown: "a <b>bold</b> <i>word</i>")
        #expect(bold.string == "a bold word")
        #expect(try #require(bold.attribute(.font, at: 2, effectiveRange: nil) as? PlatformFont).isBold)
        #expect(try #require(bold.attribute(.font, at: 7, effectiveRange: nil) as? PlatformFont).isItalic)

        // A cell stays on one line.
        #expect(try table("| a | b |\n|---|---|\n| 1<br>2 | x<sup>2</sup> |").rows.last == ["1 2", "x²"])
    }
}
