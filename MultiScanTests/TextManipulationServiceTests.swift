//
//  TextManipulationServiceTests.swift
//  MultiScanTests
//

import Foundation
import Testing
@testable import MultiScan

@Suite("Text normalization and parsing")
struct TextParsingTests {
    @Test func normalizeLowercasesCollapsesAndMapsPunctuation() {
        #expect(TextManipulationService.normalize("  Chapter — One  “Quoted”  ") == "chapter - one \"quoted\"")
        #expect(TextManipulationService.normalize("It’s") == "it's")
        #expect(TextManipulationService.normalize("") == "")
    }

    @Test(arguments: [
        ("42", 42), ("1,234", 1234), ("9,999", 9999), ("7", 7)
    ])
    func parsesNumericTokens(token: String, expected: Int) {
        #expect(TextManipulationService.parseNumericToken(token) == expected)
    }

    @Test(arguments: ["100000", "12,3,", ",123", "1,,2", "abc", "", "12a"])
    func rejectsInvalidNumericTokens(token: String) {
        #expect(TextManipulationService.parseNumericToken(token) == nil)
    }

    @Test func extractsPageNumberPatterns() {
        #expect(TextManipulationService.extractPageNumber(from: "42")?.number == 42)
        #expect(TextManipulationService.extractPageNumber(from: "Page 42.")?.numberText == "42")
        #expect(TextManipulationService.extractPageNumber(from: "p. 7")?.number == 7)
        #expect(TextManipulationService.extractPageNumber(from: "- 12 -")?.number == 12)
        #expect(TextManipulationService.extractPageNumber(from: "Chapter 1") == nil)
        #expect(TextManipulationService.extractPageNumber(from: "pencil") == nil)
    }

    @Test func decomposesHeaderLines() {
        let trailing = TextManipulationService.decomposeHeaderLine("chapter 1 of 3 42")
        #expect(trailing.coreText == "chapter 1 of 3")
        #expect(trailing.pageNumber == 42)

        let leading = TextManipulationService.decomposeHeaderLine("42 chapter one")
        #expect(leading.coreText == "chapter one")
        #expect(leading.pageNumber == 42)

        let numberOnly = TextManipulationService.decomposeHeaderLine("42")
        #expect(numberOnly.coreText == "")
        #expect(numberOnly.pageNumber == 42)

        let plain = TextManipulationService.decomposeHeaderLine("hello world")
        #expect(plain.coreText == "hello world")
        #expect(plain.pageNumber == nil)
    }

    @Test func wordCount() {
        #expect(TextStatistics.wordCount(of: "one two  three\nfour") == 4)
        #expect(TextStatistics.wordCount(of: "") == 0)
    }
}

@Suite("Text removal")
struct TextRemovalTests {
    @Test func replaceLineBreaksHandlesEveryLineEnding() {
        let text = NSMutableAttributedString(string: "a\r\nb\nc\rd")
        TextManipulationService.replaceLineBreaks(in: text)
        #expect(text.string == "a b c d")
        #expect(TextManipulationService.removingLineBreaks(from: NSAttributedString(string: "x\ny")).string == "x y")
    }

    /// What `text` is without `pieces`, each given as it stands on one of its lines (counting those that have something on them).
    private func removing(_ pieces: [(String, line: Int)], from text: String) -> String {
        let mutable = NSMutableAttributedString(string: text)
        TextManipulationService.remove(pieces.map { Fixtures.furniture($0.0, onLine: $0.line, of: text) }, from: mutable)
        return mutable.string
    }

    @Test func aNumberBesideAHeaderLeavesTheHeader() {
        #expect(removing([("42", 0)], from: "Chapter 1    42\nBody") == "Chapter 1\nBody")
        #expect(removing([("42", 0)], from: "42 Chapter 1\nBody") == "Chapter 1\nBody")
        #expect(removing([("42", 0)], from: "LEFT 42 RIGHT\nBody") == "LEFT RIGHT\nBody")
    }

    @Test func aLineWithNothingLeftOnItGoesWhole() {
        #expect(removing([("42", 0)], from: "42\nBody text") == "Body text")
        #expect(removing([("42", 1)], from: "Body text\n42") == "Body text")
        #expect(removing([("- 42 -", 1)], from: "Body text\n  - 42 -  ") == "Body text")
        // A header and its number, together the whole line; and on two lines at the end, with the one line break between them wanted by both.
        #expect(removing([("42", 0), ("THE GREAT BOOK", 0)], from: "42 THE GREAT BOOK\nBody") == "Body")
        #expect(removing([("THE GREAT BOOK", 1), ("42", 2)], from: "Body\nTHE GREAT BOOK\n42") == "Body")
        #expect(removing([("42", 0)], from: "42") == "")
    }

    /// A header the page's first paragraph has swallowed: it goes with its number, and the paragraph begins where it begins.
    @Test func aHeaderStuckToTheTextComesOffCleanly() {
        let page = "42 THE WIND IN THE WILLOWS to be resting yourself among all these fellows."
        #expect(removing([("42", 0), ("THE WIND IN THE WILLOWS", 0)], from: page) == "to be resting yourself among all these fellows.")
    }

    @Test func removalCountsWindowsLineEndingsCorrectly() {
        #expect(removing([("RUNNING HEADER", 2)], from: "First line\r\nSecond line\r\nRUNNING HEADER\r\nBody stays") == "First line\r\nSecond line\r\nBody stays")
        #expect(removing([("42", 2)], from: "First\r\nSecond\r\n42") == "First\r\nSecond")
        #expect(removing([("42", 0)], from: "42\r\nFirst\r\nSecond") == "First\r\nSecond")
    }

    @Test func removalPreservesSurroundingFormatting() {
        let text = NSMutableAttributedString(string: "Bold", attributes: [.font: PageTextStyle.storageFont.applyingTraits(bold: true, italic: false)])
        text.append(NSAttributedString(string: "\n42"))
        TextManipulationService.remove([Fixtures.furniture("42", onLine: 1, of: "Bold\n42")], from: text)
        #expect(text.string == "Bold")
        let font = text.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont
        #expect(font?.isBold == true)
    }
}

@Suite("Line keys")
struct LineKeyTests {
    private func key(_ text: String) -> LineKey {
        let page = ScannedPage(pageNumber: 1, text: text)
        return page.key(of: 0..<page.units.count)
    }

    @Test func misreadingsOfALineShareAKey() {
        #expect(key("THE GREAT B0OK").bytes == key("The Great Book.").bytes)
        #expect(key("Histoire de la langue française").bytes == key("HISTOIRE DE LA LANGUE FRANCAISE").bytes)
        #expect(key("THE MIND- STUFF THEORY").bytes == key("The Mind-Stuff Theory").bytes)
        // Numbers stand apart from it, Roman ones too, even with an l for an I.
        #expect(key("EXODUS XIV, XV").bytes == key("Exodus 14").bytes)
        #expect(key("EXODUS XIV, XV").numbers == [14, 15])
        #expect(key("CHAP. XXXVll").numbers == [37])
        #expect(key("civil did mix").bytes.count == "civildid".count)
    }

    /// The comparison that runs for every line of a project gives up early and looks at a band of the table only; its answers have to be those of the whole table. And the check in front of it may never turn away a pair it would have accepted.
    @Test func theQuickComparisonAgreesWithTheFullOne() {
        func fullDistance(_ a: [UInt8], _ b: [UInt8]) -> Int {
            var row = Array(0...b.count)
            for (i, x) in a.enumerated() {
                var diagonal = row[0]
                row[0] = i + 1
                for (j, y) in b.enumerated() {
                    let above = row[j + 1]
                    row[j + 1] = min(diagonal + (x == y ? 0 : 1), min(above, row[j]) + 1)
                    diagonal = above
                }
            }
            return row[b.count]
        }
        var seed: UInt64 = 42
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        let alphabet = Array("abcde")
        var pairs = [("kitten", "sitting"), ("", ""), ("", "ab"), ("abc", ""), ("same", "same"), ("riteintherain", "rileintherain"), ("xabcdefgh", "abcdefghx")]
        // Mostly near each other, where the band and the early exit matter.
        for _ in 0..<600 {
            var changed = (0..<(3 + next(24))).map { _ in alphabet[next(alphabet.count)] }
            let original = String(changed)
            for _ in 0..<next(6) {
                switch next(3) {
                case 0 where !changed.isEmpty: changed.remove(at: next(changed.count))
                case 1: changed.insert(alphabet[next(alphabet.count)], at: next(changed.count + 1))
                default: if !changed.isEmpty { changed[next(changed.count)] = alphabet[next(alphabet.count)] }
                }
            }
            pairs.append((original, String(changed)))
        }
        var quick = KeyDistance()
        for (first, second) in pairs {
            let a = key(first), b = key(second)
            let exact = fullDistance(a.bytes, b.bytes)
            for limit in 0...6 {
                #expect(quick.distance(a.bytes, b.bytes, limit: limit) == (exact <= limit ? exact : nil), "\(first) / \(second) within \(limit)")
                #expect(quick.distance(b.bytes, a.bytes, limit: limit) == (exact <= limit ? exact : nil), "\(second) / \(first) within \(limit)")
            }
            #expect(LineKey.mayBeWithin(exact, a.signature, b.signature), "\(first) / \(second)")
        }
    }
}
