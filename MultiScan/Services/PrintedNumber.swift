//
//  PrintedNumber.swift
//  MultiScan
//
//  A page number as it is printed on a page, and what the numbers that are printed say about the pages that have none.
//
//  ## The pages in between
//  Many pages of a book are counted and don't show it: a chapter's first page, a full-page picture, the title page. Where page numbers are detected (`PageNumberDetector`), such a page gets the number that the pages around it leave for it, and none when they don't leave exactly one (`PrintedNumber.completing(_:)`):
//  - **Between two numbers**: when there are as many pages as numbers missing. 100, ?, 102 is 101. 100, ?, ?, 102 is a page too many (a plate, a page scanned twice) and 100, ?, 104 some too few; nothing says which, so the pages in *that* gap have no number. All other gaps are judged by themselves.
//  - **Before the first number**: counted back, as far as 1. The page before 2 is page 1, and what comes before that isn't counted.
//  - **Where the count begins again** (Roman numerals end and Arabic ones begin, an appendix starts over, the next chapter's "4-1"): counted back in the same way, but only if that gets to 1 before it gets to the last number of the count before. xii, ?, ?, 2 has one page 1 and one page without a number; xii, ?, 40 says nothing about the page in the middle.
//  - **After the last number**: nothing. Blank pages and a back cover would go on counting.
//
//  This is worked out whenever the labels are (`PageNumbering.detectedLabels(of:)`). So a gap that didn't add up closes by itself: 100, ?, ?, 102 has its 101 once the superfluous page is deleted, or marked as unnumbered.
//
//  Worked out alone, a number would be lost with the pages that say so: page 101 is only 101 between 100 and 102. So whatever takes a page away from beside it, or puts one there, has its number stored first (`PageNumberKeeper`).
//

import Foundation

/// A page number as it is printed: "42", "xii", "XII", "3-12", and "42–43" for a scan of facing pages. `label` is its written form, and the form it is stored in (`Page.printedNumber`): `init(_:)` has to go on reading what earlier versions wrote.
nonisolated struct PrintedNumber: Sendable, Equatable {
    enum Series: Sendable, Equatable {
        case arabic
        case roman
        case capitalRoman
        /// Counted by chapter or part: "3-", in "3-12"; "A", in "A4".
        case prefixed(String)
    }

    var series: Series
    var first: Int
    /// More than `first` on a scan of facing pages.
    var last: Int

    init(series: Series, first: Int, last: Int? = nil) {
        self.series = series
        self.first = first
        self.last = max(first, last ?? first)
    }

    /// Whether these are the numbers of a scan of facing pages.
    var isSpread: Bool { last > first }

    /// Between the two numbers of a spread. An en dash, and never a hyphen, which belongs to the number itself ("3-12").
    static let spreadSeparator: Character = "–"

    var label: String {
        // Most numbers of a book are this, and all of them are written out whenever the labels are worked out.
        if case .arabic = series, !isSpread { return String(first) }
        return parts.joined(separator: String(Self.spreadSeparator))
    }

    /// Each number by itself: "42" and "43" of "42–43".
    var parts: [String] {
        (isSpread ? [first, last] : [first]).map { value in
            switch series {
            case .arabic: String(value)
            case .roman: PageNumbering.romanNumeral(value).lowercased()
            case .capitalRoman: PageNumbering.romanNumeral(value)
            case .prefixed(let prefix): prefix + String(value)
            }
        }
    }

    // MARK: Reading a label

    init?(_ label: String) {
        if let value = Self.plainNumber(label) {
            self.init(series: .arabic, first: value)
            return
        }
        let parts = label.split(separator: Self.spreadSeparator, omittingEmptySubsequences: false)
        guard parts.count <= 2, let first = parts.first.flatMap(Self.read) else { return nil }
        guard parts.count == 2 else {
            self.init(series: first.series, first: first.value)
            return
        }
        guard let last = Self.read(parts[1]), last.series == first.series, last.value > first.value else { return nil }
        self.init(series: first.series, first: first.value, last: last.value)
    }

    /// The value of a label of up to six digits and nothing else, as nearly all of them are; `nil` for any other, which `init(_:)` then takes apart. The labels of a whole project are read for every page turned, and comparing them character by character was most of the time that took.
    private static func plainNumber(_ label: String) -> Int? {
        var value = 0
        var count = 0
        for byte in label.utf8 {
            // Six digits are at most `PageNumbering.maximumStartValue`.
            guard count < 6, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
            count += 1
        }
        return value > 0 ? value : nil
    }

    /// What someone typed for the number on a page. More is let through than in a label: a Roman numeral in mixed case, any dash.
    ///
    /// "42-43" is a scan of facing pages — but in a project whose pages are counted by chapter, "3-4" is page 4 of chapter 3.
    init?(typed text: String, isCountedByChapter: Bool = false) {
        let text = Self.normalized(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        if !isCountedByChapter, parts.count == 2, let first = Self.read(parts[0]), let last = Self.read(parts[1]), first.series == last.series, last.value == first.value + 1 {
            self.init(series: first.series, first: first.value, last: last.value)
        } else if let number = Self.read(Substring(text)) {
            self.init(series: number.series, first: number.value)
        } else if let value = PageNumbering.value(ofRomanNumeral: text) {
            self.init(series: .roman, first: value)
        } else {
            return nil
        }
    }

    /// With every kind of dash as a hyphen.
    static func normalized(_ text: String) -> String {
        String(text.map { "\u{2010}\u{2011}\u{2012}\u{2013}\u{2014}\u{2212}".contains($0) ? "-" : $0 })
    }

    /// A number that isn't a spread's.
    private static func read(_ text: Substring) -> (series: Series, value: Int)? {
        let start = text.lastIndex { !("0"..."9").contains($0) }.map(text.index(after:)) ?? text.startIndex
        let digits = text[start...], prefix = text[..<start]
        guard !digits.isEmpty else {
            guard let value = PageNumbering.value(ofRomanNumeral: String(text)) else { return nil }
            if text.allSatisfy(\.isLowercase) { return (.roman, value) }
            return text.allSatisfy(\.isUppercase) ? (.capitalRoman, value) : nil
        }
        // Larger ones overflow, see `maximumStartValue`.
        guard let value = Int(digits), (1...PageNumbering.maximumStartValue).contains(value) else { return nil }
        guard !prefix.isEmpty else { return (.arabic, value) }
        // "A", "A-", "3-", "A4-": what `PageNumberFinder.parse` takes for the beginning of a page number.
        guard prefix.count <= 6, prefix.first != "-", prefix.dropLast().allSatisfy({ $0.isUppercase || $0.isNumber }),
              prefix.last == "-" || prefix.allSatisfy(\.isUppercase) else { return nil }
        return (.prefixed(String(prefix)), value)
    }
}

// MARK: - Pages without a number

nonisolated extension PrintedNumber {
    /// What is known about the number of a page.
    enum Mark: Sendable, Equatable {
        /// It is printed there, or someone said so.
        case printed(PrintedNumber)
        /// None is to be seen. The page may well be counted.
        case unknown
        /// None is to be seen, and it isn't this one; `nil`: it has none at all. A gap that would give it that number doesn't add up.
        case isNot(PrintedNumber?)
        /// Someone said that the page isn't counted: the pages around it are judged as if it weren't there.
        case uncounted
    }

    /// The number of every page, given what is known about each, in page order (see the file comment).
    static func completing(_ marks: [Mark]) -> [PrintedNumber?] {
        var result = [PrintedNumber?](repeating: nil, count: marks.count)
        var previous: PrintedNumber?
        /// The pages since `previous` that show no number.
        var gap: [Int] = []
        for (index, mark) in marks.enumerated() {
            switch mark {
            case .uncounted:
                continue
            case .unknown, .isNot:
                gap.append(index)
            case .printed(let number):
                result[index] = number
                guard !gap.isEmpty else {
                    previous = number
                    continue
                }
                let found = Array(zip(gap, numbers(ofPages: gap.count, between: previous, and: number)))
                let isWrong = found.contains { page, number in
                    if case .isNot(let other) = marks[page], let number { other == nil || other == number } else { false }
                }
                if !isWrong { for (page, number) in found { result[page] = number } }
                previous = number
                gap.removeAll(keepingCapacity: true)
            }
        }
        return result
    }

    /// The numbers of `count` pages without one that lie between two that have one, or before the first.
    private static func numbers(ofPages count: Int, between previous: PrintedNumber?, and next: PrintedNumber) -> [PrintedNumber?] {
        let none = [PrintedNumber?](repeating: nil, count: count)
        guard count > 0 else { return [] }

        if let previous, previous.series == next.series, previous.last < next.first {
            let missing = next.first - previous.last - 1
            if missing == count {
                return (1...count).map { PrintedNumber(series: next.series, first: previous.last + $0) }
            }
            // Scans of facing pages take two numbers each.
            if previous.isSpread || next.isSpread, missing == 2 * count {
                return (0..<count).map { PrintedNumber(series: next.series, first: previous.last + 1 + 2 * $0, last: previous.last + 2 + 2 * $0) }
            }
            return none
        }

        // Nothing before it, or a count that begins again.
        var counted: [PrintedNumber] = []
        var first = next.first
        while counted.count < count, first > 1 {
            let last = first - 1
            first = next.isSpread ? max(1, last - 1) : last
            counted.append(PrintedNumber(series: next.series, first: first, last: last))
        }
        guard previous == nil || first == 1 else { return none }
        return none.dropLast(counted.count) + counted.reversed()
    }
}
