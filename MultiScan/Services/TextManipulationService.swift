// TextManipulationService may be useful for exaptation from MultiScan.
// Based on the version from MultiScan v2.x releases

import Foundation

/// Single source of truth for word/character counting across editor, cache, and export.
/// Inline attachments (U+FFFC placeholders) never count as words or characters.
nonisolated enum TextStatistics {
    static func wordCount(of text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0 == "\u{FFFC}" }).count
    }

    static func characterCount(of text: String) -> Int {
        text.strippingAttachmentCharacters().count
    }
}

/// Service for programmatic text transformations on NSAttributedString, and for reading single lines.
///
/// Edits compute ranges on plain text and delete them from `NSMutableAttributedString`, which preserves formatting attributes on the surrounding text automatically.
///
/// What is on a project's pages besides their text — page numbers, running heads, footnotes — is found by `DocumentStructure`, which looks at all of them together. The functions here that look at one line by itself (`extractPageNumber`, `decomposeHeaderLine`) can only say what it looks like. They tidy lines that are about to be shown or handed to a model; nothing may be removed from a page on their word.
///
/// `nonisolated`: pure functions, run on the cooperative pool and on the main actor by the editor.
nonisolated enum TextManipulationService {

    // MARK: - Line Break Removal

    /// Replaces all line break characters (\n, \r\n, \r) with single spaces, in place.
    /// Editing through `mutableString` preserves attributes on the surrounding text.
    static func replaceLineBreaks(in text: NSMutableAttributedString) {
        let mutable = text.mutableString
        for lineBreak in ["\r\n", "\n", "\r"] {
            mutable.replaceOccurrences(
                of: lineBreak,
                with: " ",
                range: NSRange(location: 0, length: mutable.length)
            )
        }
    }

    /// Non-mutating variant of `replaceLineBreaks(in:)`.
    static func removingLineBreaks(from text: NSAttributedString) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: text)
        replaceLineBreaks(in: mutable)
        return mutable
    }

    // MARK: - Removing Page Furniture

    /// Takes page numbers and running heads out of a page's text, in place.
    ///
    /// They were found by an analysis of the page's *stored* text, and `text` can be a later version of it: the editor's, with something typed since, or with illustrations and tables, which the analysis doesn't see. So each is looked up again (`location(of:in:)`), and one that isn't there exactly as it was stays where it is.
    static func remove(_ pieces: [PageFurniture], from text: NSMutableAttributedString) {
        for range in removalRanges(of: pieces, in: text.string).reversed() {
            text.deleteCharacters(in: range)
        }
    }

    /// The ranges to delete for `pieces`, ascending and apart from each other.
    ///
    /// - **The whole line goes**, with its line break, when nothing is left on it: a page number by itself, or a header with its number.
    /// - **Only the piece goes**, with the spaces before it (or, at the start of a line, after it), when it shares its line with other text: "Chapter 1    42" → "Chapter 1".
    ///
    /// An illustration on the line counts as something left on it. Everything is measured in UTF-16 units on `NSString` line ranges, which is what the attributed string is edited in and which count a "\r\n" the same way everywhere.
    static func removalRanges(of pieces: [PageFurniture], in plainText: String) -> [NSRange] {
        let string = plainText as NSString
        let found = pieces.compactMap { location(of: $0, in: string) }.sorted { $0.location < $1.location }
        guard !found.isEmpty else { return [] }

        var ranges: [NSRange] = []
        let lines = textLines(of: string)
        for (index, line) in lines.enumerated() {
            let onLine = found.filter { $0.location >= line.content.location && NSMaxRange($0) <= NSMaxRange(line.content) }
            guard !onLine.isEmpty else { continue }
            let isEmptied = (line.content.location..<NSMaxRange(line.content)).allSatisfy { position in
                isSpace(string.character(at: position)) || onLine.contains { NSLocationInRange(position, $0) }
            }
            if isEmptied {
                ranges.append(wholeLineRange(at: index, in: lines))
                continue
            }
            // A header and its number go together: apart, each would leave the space between them.
            let together = onLine.reduce(into: [NSRange]()) { result, piece in
                if let last = result.last, (NSMaxRange(last)..<max(NSMaxRange(last), piece.location)).allSatisfy({ isSpace(string.character(at: $0)) }) {
                    result[result.count - 1] = NSUnionRange(last, piece)
                } else {
                    result.append(piece)
                }
            }
            for piece in together {
                var start = piece.location, end = NSMaxRange(piece)
                while start > line.content.location, isSpace(string.character(at: start - 1)) { start -= 1 }
                if start == line.content.location {
                    // The first thing on the line: what is behind it moves up.
                    while end < NSMaxRange(line.content), isSpace(string.character(at: end)) { end += 1 }
                } else if end < NSMaxRange(line.content), !isSpace(string.character(at: end)), start < piece.location {
                    // In front of something that isn't set off from it: one space stays.
                    start += 1
                }
                ranges.append(NSRange(location: start, length: end - start))
            }
        }

        // Neighbors as one: two lines at the end of a text both want the line break between them.
        var merged = ranges.reduce(into: [NSRange]()) { result, range in
            if let last = result.last, range.location <= NSMaxRange(last) {
                result[result.count - 1] = NSUnionRange(last, range)
            } else {
                result.append(range)
            }
        }
        // And then the one before them goes: a text that didn't end with a line break doesn't end with one now.
        if let last = merged.last, NSMaxRange(last) == string.length, last.location > 0, !isLineBreak(string.character(at: string.length - 1)), isLineBreak(string.character(at: last.location - 1)) {
            let lineBreak = string.rangeOfComposedCharacterSequence(at: last.location - 1)
            merged[merged.count - 1] = NSUnionRange(lineBreak, last)
        }
        return merged
    }

    /// Where a piece of page furniture is now: at the same place, or — with the same characters around it — at the place closest to that. Measured from the end of the page the piece is near, since what was added or taken away in between moves the rest.
    private static func location(of piece: PageFurniture, in string: NSString) -> NSRange? {
        let length = (piece.text as NSString).length
        guard length > 0 else { return nil }

        func isPiece(at range: NSRange) -> Bool {
            guard NSMaxRange(range) <= string.length, string.substring(with: range) == piece.text else { return false }
            return isPreceded(range.location, by: piece.before) && isFollowed(NSMaxRange(range), by: piece.after)
        }
        /// Behind the same characters as before; nothing before means the start of a line.
        func isPreceded(_ location: Int, by text: String) -> Bool {
            let count = (text as NSString).length
            guard count > 0 else { return isBlankUpToLineBreak(from: location - 1, step: -1) }
            return location >= count && string.substring(with: NSRange(location: location - count, length: count)) == text
        }
        func isFollowed(_ location: Int, by text: String) -> Bool {
            let count = (text as NSString).length
            guard count > 0 else { return isBlankUpToLineBreak(from: location, step: 1) }
            return location + count <= string.length && string.substring(with: NSRange(location: location, length: count)) == text
        }
        func isBlankUpToLineBreak(from location: Int, step: Int) -> Bool {
            var position = location
            while position >= 0, position < string.length {
                let unit = string.character(at: position)
                if isLineBreak(unit) { return true }
                // An illustration that was put on the line.
                guard isSpace(unit) || unit == attachmentCharacter else { return false }
                position += step
            }
            return true
        }

        if isPiece(at: piece.range) { return piece.range }
        var best: (range: NSRange, distance: Int)?
        var search = NSRange(location: 0, length: string.length)
        while search.length >= length {
            let range = string.range(of: piece.text, options: .literal, range: search)
            guard range.location != NSNotFound else { break }
            if isPiece(at: range) {
                let distance = piece.isAtTop ? abs(range.location - piece.range.location) : string.length - range.location
                if best == nil || distance < best!.distance { best = (range, distance) }
            }
            search = NSRange(location: range.location + 1, length: string.length - range.location - 1)
        }
        return best?.range
    }

    // MARK: - Lines

    /// One line of a text: its characters, and the same range with its line break.
    private struct TextLine {
        let content: NSRange
        let enclosing: NSRange
    }

    /// The lines of `string`, empty ones included, by every line break Foundation knows ("\n", "\r\n", "\r", U+2028…).
    private static func textLines(of string: NSString) -> [TextLine] {
        var lines: [TextLine] = []
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: [.byLines, .substringNotRequired]) { _, content, enclosing, _ in
            lines.append(TextLine(content: content, enclosing: enclosing))
        }
        return lines
    }

    private static let attachmentCharacter: unichar = 0xFFFC

    /// A space of any width, but no line break.
    private static func isSpace(_ unit: unichar) -> Bool {
        Unicode.Scalar(unit).map(CharacterSet.whitespaces.contains) ?? false
    }

    private static func isLineBreak(_ unit: unichar) -> Bool {
        Unicode.Scalar(unit).map(CharacterSet.newlines.contains) ?? false
    }

    /// A whole line and one line break: its own, or — for a last line that has none — the one before it.
    private static func wholeLineRange(at index: Int, in lines: [TextLine]) -> NSRange {
        let line = lines[index]
        if line.enclosing.length > line.content.length || index == 0 {
            return line.enclosing
        }
        let previousEnd = NSMaxRange(lines[index - 1].content)
        return NSRange(location: previousEnd, length: NSMaxRange(line.content) - previousEnd)
    }

    // MARK: - Text Normalization

    /// Normalizes text for fuzzy matching across OCR variations.
    /// Lowercases, collapses whitespace, normalizes dashes and smart quotes.
    static func normalize(_ text: String) -> String {
        var result = text.lowercased()
        // Normalize dash variants to hyphen-minus
        result = result.replacingOccurrences(of: "\u{2014}", with: "-") // em-dash
        result = result.replacingOccurrences(of: "\u{2013}", with: "-") // en-dash
        result = result.replacingOccurrences(of: "\u{2012}", with: "-") // figure-dash
        result = result.replacingOccurrences(of: "\u{2212}", with: "-") // minus sign
        // Normalize smart quotes
        result = result.replacingOccurrences(of: "\u{201C}", with: "\"") // left double
        result = result.replacingOccurrences(of: "\u{201D}", with: "\"") // right double
        result = result.replacingOccurrences(of: "\u{2018}", with: "'")  // left single
        result = result.replacingOccurrences(of: "\u{2019}", with: "'")  // right single
        // Collapse whitespace
        result = result.components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return result.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Single Lines

    /// Attempts to extract a page number from a single line of text.
    /// Matches standalone numbers, "Page X", "p. X", and "- X -" patterns.
    /// Also returns the text of the matched number portion for token-level removal.
    static func extractPageNumber(from line: String) -> (number: Int, numberText: String)? {
        let normalized = normalize(line)
        guard !normalized.isEmpty else { return nil }

        // Pattern 1: Standalone number (e.g., "42", "1,234")
        if let num = parseNumericToken(normalized) {
            return (num, normalized)
        }

        // Pattern 2: "page X" or "page X." (e.g., "page 42", "Page 42.")
        if let rest = dropPrefix("page ", from: normalized) {
            let cleaned = rest.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if let num = parseNumericToken(cleaned) {
                return (num, cleaned)
            }
        }

        // Pattern 3: "p. X" or "p X" (e.g., "p. 42", "p 42")
        if normalized.hasPrefix("p") {
            let afterP = String(normalized.dropFirst())
                .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            if let num = parseNumericToken(afterP) {
                return (num, afterP)
            }
        }

        // Pattern 4: "- X -" centered page number (e.g., "- 42 -")
        if normalized.hasPrefix("-") && normalized.hasSuffix("-") {
            let inner = normalized.dropFirst().dropLast()
                .trimmingCharacters(in: .whitespaces)
            if let num = parseNumericToken(inner) {
                return (num, inner)
            }
        }

        return nil
    }

    /// Parses a numeric token that may contain thousands-separator commas.
    /// Enforces a maximum of 5 characters (digits + commas) to limit to reasonable page numbers.
    /// Returns nil for non-numeric input or tokens exceeding the length limit.
    static func parseNumericToken(_ text: String) -> Int? {
        guard !text.isEmpty, text.count <= 5 else { return nil }

        // Must contain only digits and commas
        guard text.allSatisfy({ $0.isNumber || $0 == "," }) else { return nil }

        // Must not start or end with comma
        guard !text.hasPrefix(","), !text.hasSuffix(",") else { return nil }

        // Must not have consecutive commas
        guard !text.contains(",,") else { return nil }

        // Remove commas and parse
        let digitsOnly = text.replacingOccurrences(of: ",", with: "")
        guard !digitsOnly.isEmpty else { return nil }
        return Int(digitsOnly)
    }

    /// Checks if a string starts with a prefix and returns the remainder
    private static func dropPrefix(_ prefix: String, from string: String) -> String? {
        guard string.hasPrefix(prefix) else { return nil }
        return String(string.dropFirst(prefix.count))
    }

    /// Result of decomposing a header line into its text and number parts
    struct LineComponents: Sendable {
        let coreText: String    // normalized text without trailing/leading number
        let pageNumber: Int?    // extracted trailing/leading number, if any
        let fullNormalized: String // the original normalized line
    }

    /// Splits a normalized line into its header text and optional trailing/leading page number.
    /// Only strips numbers at the edges, not embedded ones (e.g., "chapter 1 of 3 42" → core: "chapter 1 of 3", number: 42).
    static func decomposeHeaderLine(_ normalizedLine: String) -> LineComponents {
        let tokens = normalizedLine.split(separator: " ").map(String.init)
        guard !tokens.isEmpty else {
            return LineComponents(coreText: "", pageNumber: nil, fullNormalized: normalizedLine)
        }

        // Check if last token is a standalone number
        if tokens.count > 1, let num = parseNumericToken(tokens.last!) {
            let coreTokens = tokens.dropLast()
            return LineComponents(
                coreText: coreTokens.joined(separator: " "),
                pageNumber: num,
                fullNormalized: normalizedLine
            )
        }

        // Check if first token is a standalone number
        if tokens.count > 1, let num = parseNumericToken(tokens.first!) {
            let coreTokens = tokens.dropFirst()
            return LineComponents(
                coreText: coreTokens.joined(separator: " "),
                pageNumber: num,
                fullNormalized: normalizedLine
            )
        }

        // Single token that's a number
        if tokens.count == 1, let num = parseNumericToken(tokens[0]) {
            return LineComponents(coreText: "", pageNumber: num, fullNormalized: normalizedLine)
        }

        // No number found
        return LineComponents(coreText: normalizedLine, pageNumber: nil, fullNormalized: normalizedLine)
    }
}
