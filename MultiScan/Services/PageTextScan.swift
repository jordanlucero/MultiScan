//
//  PageTextScan.swift
//  MultiScan
//
//  The one pass over a page's characters that everything else in the structure analysis stands on (see DocumentStructure.swift for what the analysis is).
//
//  ## Why it is written like this
//  A project can be a thousand pages of a few thousand characters each, and the analysis runs again after every edit. Walking a `String` by `Character`, or lowercasing and splitting it line by line, costs a few hundred nanoseconds per character — most of a second for a book. Here a page is copied into UTF-16 units once and read once, with **one table lookup per unit** (`CharacterTable`) answering every question at the same time: is it a letter, a digit, a capital, a space, a line break, and which byte stands for it when lines are compared.
//
//  UTF-16 because that is what the results are used in: every range the analysis reports is an `NSRange` into the page's text as an `NSString`, and no conversion is needed anywhere in between.
//
//  ## Comparing lines: keys
//  Two readings of the same running head are rarely the same string: "THE WIND IN THE WILLOWS", "THE WIND lN THK WILLOWS", "The Wind in the Willows.". A line is therefore compared by its **key**: letters only — one case, no accents, no spaces or punctuation — with the characters that scanning confuses (i/l/1, o/0, s/5, b/8, z/2) mapped to one of each pair. A number standing alone is left out of the key and kept beside it — Roman numerals too, misread ones included ("XXXVll") — since numbers are what *differs* between two pages of the same header ("Exodus 3", "EXODUS III, IV").
//

import Foundation

// MARK: - Characters

/// What the analysis needs to know about a character, by its UTF-16 unit: flags in the high byte, the key byte (0: not part of a key) in the low one.
nonisolated struct CharacterTable: Sendable {
    static let letter: UInt16 = 1 << 8
    static let digit: UInt16 = 1 << 9
    static let uppercase: UInt16 = 1 << 10
    static let lowercase: UInt16 = 1 << 11
    static let space: UInt16 = 1 << 12
    static let lineBreak: UInt16 = 1 << 13
    /// Ends a sentence: . ! ? and their relatives.
    static let sentenceEnd: UInt16 = 1 << 14
    /// Closes what was opened: quotation marks and brackets that may follow a sentence's end.
    static let closing: UInt16 = 1 << 15

    static let alphanumeric: UInt16 = letter | digit

    /// 65,536 entries, built the first time they are needed (a few milliseconds, once per launch).
    static let shared = CharacterTable()

    let entries: [UInt16]

    private init() {
        var entries = [UInt16](repeating: 0, count: 1 << 16)
        for value in 0..<(1 << 16) {
            guard let scalar = Unicode.Scalar(UInt32(value)) else { continue }   // surrogates stay "none of these"
            entries[value] = Self.entry(for: scalar)
        }
        self.entries = entries
    }

    private static func entry(for scalar: Unicode.Scalar) -> UInt16 {
        let value = scalar.value
        switch value {
        case 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029:
            return lineBreak
        case 0x09, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000:
            return space
        // An inline attachment's placeholder and invisible characters are nothing at all: a line holding only those is a blank line.
        case 0xFFFC, 0x200B...0x200F, 0x2060, 0xFEFF, 0x00AD:
            return space
        case 0x2E, 0x21, 0x3F, 0x2026, 0x3002, 0xFF01, 0xFF0E, 0xFF1F, 0x061F, 0x06D4, 0x0964:
            return sentenceEnd
        case 0x22, 0x27, 0x29, 0x5D, 0x7D, 0xBB, 0x2019, 0x201D, 0x203A, 0x300D, 0x300F, 0xFF09:
            return closing
        default:
            break
        }
        let properties = scalar.properties
        if properties.numericType == .decimal {
            return digit | UInt16(keyByte(forDigit: Int(properties.numericValue ?? 0)))
        }
        guard properties.isAlphabetic else { return 0 }
        var flags = letter
        if properties.isUppercase { flags |= uppercase }
        if properties.isLowercase { flags |= lowercase }
        return flags | UInt16(keyByte(forLetter: scalar))
    }

    /// Digits as the letters they are mistaken for, so "B0OK" and "BOOK" have one key.
    private static func keyByte(forDigit digit: Int) -> UInt8 {
        switch digit {
        case 0: UInt8(ascii: "o")
        case 1: UInt8(ascii: "l")
        case 2: UInt8(ascii: "z")
        case 5: UInt8(ascii: "s")
        case 8: UInt8(ascii: "b")
        default: UInt8(ascii: "0") + UInt8(digit)
        }
    }

    private static func keyByte(forLetter scalar: Unicode.Scalar) -> UInt8 {
        var base = scalar
        // Accented Latin letters by their plain letter. Only the Latin blocks: everything else either has no accents or is told apart by them.
        if (0xC0...0x24F).contains(scalar.value) || (0x1E00...0x1EFF).contains(scalar.value) || (0xFB00...0xFB06).contains(scalar.value) || (0xFF21...0xFF5A).contains(scalar.value) {
            let plain = String(scalar).folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil).decomposedStringWithCompatibilityMapping
            base = plain.unicodeScalars.first ?? scalar
        }
        if base.isASCII {
            let byte = UInt8(ascii: base) | 0x20
            return byte == UInt8(ascii: "i") ? UInt8(ascii: "l") : byte
        }
        // Another script: any byte will do as long as it is always the same one. Collisions only make two lines look a little more alike.
        let lower = scalar.properties.lowercaseMapping.unicodeScalars.first?.value ?? scalar.value
        return 0x80 | UInt8(truncatingIfNeeded: (lower &* 31) ^ (lower >> 7)) & 0x7F
    }

    /// The value of a decimal digit in any script. Only for units flagged `digit`.
    static func digitValue(_ unit: UInt16) -> Int {
        if unit >= 0x30, unit <= 0x39 { return Int(unit) - 0x30 }
        return Unicode.Scalar(unit).flatMap { $0.properties.numericValue }.map(Int.init) ?? 0
    }
}

// MARK: - Lines

/// A line of a page that has something on it. Positions are UTF-16 offsets into the page's text, without the spaces around the line.
nonisolated struct ScannedLine: Sendable {
    var start: Int32
    var end: Int32
    var letters: Int32 = 0
    var digits: Int32 = 0
    var uppercase: Int32 = 0
    /// Spaces beyond the first of each run of them.
    var extraSpaces: Int32 = 0

    /// How long its text is, a run of spaces counted as one: a model may write the header's place on the paper into its line, "SCENE II.]", twenty spaces, "HAMLET.". (Positions come from `range`.)
    var length: Int { Int(end - start - extraSpaces) }
    var alphanumerics: Int32 { letters + digits }
    var range: Range<Int> { Int(start)..<Int(end) }
}

/// One page, read once.
nonisolated struct ScannedPage: Sendable {
    let pageNumber: Int
    let units: [UInt16]
    /// Only the lines that have something on them.
    let lines: [ScannedLine]

    init(pageNumber: Int, text: String) {
        self.pageNumber = pageNumber
        let units = Array(text.utf16)
        self.units = units
        self.lines = Self.lines(of: units)
    }

    private static func lines(of units: [UInt16]) -> [ScannedLine] {
        var lines: [ScannedLine] = []
        lines.reserveCapacity(units.count / 48 + 4)
        CharacterTable.shared.entries.withUnsafeBufferPointer { table in
            units.withUnsafeBufferPointer { units in
                var line = ScannedLine(start: -1, end: 0)
                var index = 0
                let count = units.count
                func finishLine() {
                    if line.start >= 0 { lines.append(line) }
                    line = ScannedLine(start: -1, end: 0)
                }
                while index < count {
                    let entry = table[Int(units[index])]
                    if entry & CharacterTable.lineBreak != 0 {
                        finishLine()
                        // "\r\n" is one line break.
                        if units[index] == 0x0D, index + 1 < count, units[index + 1] == 0x0A { index += 1 }
                    } else if entry & CharacterTable.space == 0 {
                        if line.start < 0 { line.start = Int32(index) } else if Int32(index) > line.end + 1 { line.extraSpaces += Int32(index) - line.end - 1 }
                        line.end = Int32(index + 1)
                        if entry & CharacterTable.letter != 0 {
                            line.letters += 1
                            if entry & CharacterTable.uppercase != 0 { line.uppercase += 1 }
                        } else if entry & CharacterTable.digit != 0 {
                            line.digits += 1
                        }
                    }
                    index += 1
                }
                if line.start >= 0 { finishLine() }
            }
        }
        return lines
    }

    func string(_ range: Range<Int>) -> String {
        String(decoding: units[range], as: UTF16.self)
    }
}

// MARK: - Words

/// A run of characters between spaces: the whole of it, and its core without the punctuation around it.
nonisolated struct ScannedWord: Sendable {
    var start: Int
    var end: Int
    var coreStart: Int
    var coreEnd: Int
    var letters: Int
    var digits: Int

    var range: Range<Int> { start..<end }
    var core: Range<Int> { coreStart..<coreEnd }
    var isNumber: Bool { digits > 0 && letters == 0 }
}

nonisolated extension ScannedPage {
    /// The word that begins at or after `position`, before `limit`. Words with neither a letter nor a digit ("—", "|") are skipped.
    func word(from position: Int, limit: Int) -> ScannedWord? {
        CharacterTable.shared.entries.withUnsafeBufferPointer { table in
            units.withUnsafeBufferPointer { units in
                var index = position
                while index < limit {
                    while index < limit, table[Int(units[index])] & (CharacterTable.space | CharacterTable.lineBreak) != 0 { index += 1 }
                    guard index < limit else { return nil }
                    var word = ScannedWord(start: index, end: index, coreStart: -1, coreEnd: index, letters: 0, digits: 0)
                    while index < limit {
                        let entry = table[Int(units[index])]
                        if entry & (CharacterTable.space | CharacterTable.lineBreak) != 0 { break }
                        if entry & CharacterTable.alphanumeric != 0 {
                            if word.coreStart < 0 { word.coreStart = index }
                            word.coreEnd = index + 1
                            if entry & CharacterTable.letter != 0 { word.letters += 1 } else { word.digits += 1 }
                        }
                        index += 1
                    }
                    word.end = index
                    if word.coreStart >= 0 { return word }
                }
                return nil
            }
        }
    }

    /// The word that ends at or before `position`, not before `limit`.
    func word(before position: Int, limit: Int) -> ScannedWord? {
        CharacterTable.shared.entries.withUnsafeBufferPointer { table in
            units.withUnsafeBufferPointer { units in
                var index = position
                while index > limit {
                    while index > limit, table[Int(units[index - 1])] & (CharacterTable.space | CharacterTable.lineBreak) != 0 { index -= 1 }
                    guard index > limit else { return nil }
                    var word = ScannedWord(start: index, end: index, coreStart: -1, coreEnd: -1, letters: 0, digits: 0)
                    while index > limit {
                        let entry = table[Int(units[index - 1])]
                        if entry & (CharacterTable.space | CharacterTable.lineBreak) != 0 { break }
                        if entry & CharacterTable.alphanumeric != 0 {
                            if word.coreEnd < 0 { word.coreEnd = index }
                            word.coreStart = index - 1
                            if entry & CharacterTable.letter != 0 { word.letters += 1 } else { word.digits += 1 }
                        }
                        index -= 1
                    }
                    word.start = index
                    if word.coreStart >= 0 { return word }
                }
                return nil
            }
        }
    }

    /// Every word in `range`, up to `maximum`.
    func words(in range: Range<Int>, maximum: Int = .max) -> [ScannedWord] {
        var result: [ScannedWord] = []
        var position = range.lowerBound
        while result.count < maximum, let word = word(from: position, limit: range.upperBound) {
            result.append(word)
            position = word.end
        }
        return result
    }
}

// MARK: - Keys

/// What a line is compared by (see the file comment): its letters, folded, and the numbers that stood on their own in it.
nonisolated struct LineKey: Sendable, Equatable {
    var bytes: [UInt8] = []
    /// Which *pairs* of neighboring bytes occur, one bit of 256 each. One edit — a byte put in, dropped or changed — takes away at most two pairs and brings in at most two, so two keys whose signatures differ in more than `4 × limit` bits are more than `limit` edits apart (`mayBeWithin`). Two pairs sharing a bit only ever make keys look more alike, so a real match is never ruled out — and nearly every pair of unrelated lines is, for a few instructions. (Which *bytes* occur says next to nothing about a line of fifty letters: they all have most of the alphabet.)
    var signature = SIMD4<UInt64>.zero
    /// The numbers left out of the key, in order.
    var numbers: [Int32] = []

    var count: Int { bytes.count }
    var isEmpty: Bool { bytes.isEmpty }

    /// Whether keys with these signatures can be within `limit` edits of each other at all.
    static func mayBeWithin(_ limit: Int, _ a: SIMD4<UInt64>, _ b: SIMD4<UInt64>) -> Bool {
        let difference = a ^ b
        return difference[0].nonzeroBitCount + difference[1].nonzeroBitCount + difference[2].nonzeroBitCount + difference[3].nonzeroBitCount <= 4 * limit
    }
}

nonisolated extension ScannedPage {
    /// The key of the text in `range`, at most `limit` bytes of it. `positions`, when asked for, says where in the page each byte came from.
    func key(of range: Range<Int>, limit: Int = 160, positions: UnsafeMutablePointer<[Int32]>? = nil) -> LineKey {
        var key = LineKey()
        var previous: UInt8 = 0
        key.bytes.reserveCapacity(min(range.count, limit))
        CharacterTable.shared.entries.withUnsafeBufferPointer { table in
            units.withUnsafeBufferPointer { units in
                var index = range.lowerBound
                while index < range.upperBound, key.bytes.count < limit {
                    // One word at a time: a number is only a number when nothing but digits is in its word.
                    while index < range.upperBound, table[Int(units[index])] & CharacterTable.alphanumeric == 0 { index += 1 }
                    let wordStart = index
                    var letters = 0
                    var digits = 0
                    while index < range.upperBound {
                        let entry = table[Int(units[index])]
                        if entry & CharacterTable.letter != 0 { letters += 1 } else if entry & CharacterTable.digit != 0 { digits += 1 } else { break }
                        index += 1
                    }
                    guard index > wordStart else { break }
                    if letters == 0 {
                        var value: Int32 = 0
                        for position in wordStart..<min(index, wordStart + 9) { value = value &* 10 &+ Int32(CharacterTable.digitValue(units[position])) }
                        key.numbers.append(value)
                        continue
                    }
                    if index - wordStart <= 9, let value = Self.romanNumeral(units[wordStart..<index]) {
                        key.numbers.append(value)
                        continue
                    }
                    for position in wordStart..<index where key.bytes.count < limit {
                        let byte = UInt8(truncatingIfNeeded: table[Int(units[position])])
                        guard byte != 0 else { continue }
                        // (A multiplier that spreads letter pairs evenly over the 256 bits.)
                        let pair = ((UInt32(previous) &* 37 &+ UInt32(byte)) &* 0x9E3779B1) >> 24
                        if previous != 0 { key.signature[Int(pair >> 6)] |= 1 << UInt64(pair & 63) }
                        previous = byte
                        key.bytes.append(byte)
                        positions?.pointee.append(Int32(position))
                    }
                }
            }
        }
        return key
    }
}

nonisolated extension ScannedPage {
    /// The value of a word that is a Roman numeral — in capitals, where l and 1 may stand for I, or in small letters when it has two or more.
    static func romanNumeral(_ word: Slice<UnsafeBufferPointer<UInt16>>) -> Int32? {
        var numeral = ""
        var isSmall = true, isCapital = true
        for unit in word {
            switch unit {
            case 0x49, 0x56, 0x58, 0x4C, 0x43, 0x44, 0x4D:                          // I V X L C D M
                isSmall = false
                numeral.unicodeScalars.append(Unicode.Scalar(UInt8(unit)))
            case 0x31:                                                              // 1
                numeral += "I"
            case 0x6C:                                                              // l: one stroke among capitals, fifty among small letters
                numeral += isCapital && (!isSmall || word.count > 1) ? "l" : "L"
            case 0x69, 0x76, 0x78, 0x63, 0x64, 0x6D:                                // i v x c d m
                isCapital = false
                numeral.unicodeScalars.append(Unicode.Scalar(UInt8(unit - 0x20)))
            default:
                return nil
            }
        }
        guard isCapital || (isSmall && word.count >= 2) else { return nil }
        numeral = numeral.replacingOccurrences(of: "l", with: isCapital ? "I" : "L")
        return PageNumbering.value(ofRomanNumeral: numeral).map(Int32.init)
    }
}

// MARK: - Comparing

/// Edit distance between keys, given up on as soon as it passes a limit. One value is kept and reused: its rows would otherwise be allocated for every pair.
nonisolated struct KeyDistance {
    private var row: [Int32] = []

    /// The edits between `a` and `b`, or `nil` when there are more than `limit`.
    mutating func distance(_ a: [UInt8], _ b: [UInt8], limit: Int) -> Int? {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard long.count - short.count <= limit else { return nil }
        if short.isEmpty { return long.count }
        if short == long { return 0 }
        let beyond = Int32(limit + 1)
        let width = short.count + 1
        if row.count < width { row = [Int32](repeating: 0, count: width) }
        return row.withUnsafeMutableBufferPointer { row in
            short.withUnsafeBufferPointer { short in
                long.withUnsafeBufferPointer { long in
                    for column in 0..<width { row[column] = column <= limit ? Int32(column) : beyond }
                    for line in 1...long.count {
                        // Only cells within `limit` of the diagonal can hold a value that counts.
                        let low = max(1, line - limit)
                        let high = min(short.count, line + limit)
                        guard low <= high else { return nil }
                        var diagonal = row[low - 1]
                        row[low - 1] = low == 1 && line <= limit ? Int32(line) : beyond
                        var least = row[low - 1]
                        for column in low...high {
                            let above = row[column]
                            let value = min(diagonal + (long[line - 1] == short[column - 1] ? 0 : 1), min(above, row[column - 1]) + 1)
                            row[column] = min(value, beyond)
                            least = min(least, row[column])
                            diagonal = above
                        }
                        if high < short.count { row[high + 1] = beyond }
                        if least > Int32(limit) { return nil }
                    }
                    let result = Int(row[short.count])
                    return result <= limit ? result : nil
                }
            }
        }
    }

    /// How much of `text` has to be taken, from its beginning, to come closest to `pattern`, and at how many edits. `nil` when nothing does within `limit`.
    mutating func prefix(of text: [UInt8], matching pattern: [UInt8], limit: Int) -> (length: Int, edits: Int)? {
        guard !pattern.isEmpty else { return nil }
        let columns = pattern.count
        if row.count < columns + 1 { row = [Int32](repeating: 0, count: columns + 1) }
        for column in 0...columns { row[column] = Int32(column) }
        var best: (length: Int, edits: Int)?
        if columns <= limit { best = (0, columns) }
        for line in 1...max(1, min(text.count, columns + limit)) where line <= text.count {
            var diagonal = row[0]
            row[0] = Int32(line)
            var least = row[0]
            for column in 1...columns {
                let above = row[column]
                row[column] = min(diagonal + (text[line - 1] == pattern[column - 1] ? 0 : 1), min(above, row[column - 1]) + 1)
                least = min(least, row[column])
                diagonal = above
            }
            let edits = Int(row[columns])
            if edits <= limit, best == nil || edits < best!.edits { best = (line, edits) }
            if least > Int32(limit) { break }
        }
        return best
    }
}
