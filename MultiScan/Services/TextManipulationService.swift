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

/// Service for programmatic text transformations on NSAttributedString and for
/// Smart Cleanup analysis of plain text.
///
/// Analysis operates purely on the plain text stored in the export cache (no
/// attributed string decoding). Removal operations compute ranges on plain text
/// and delete them from `NSMutableAttributedString`, which preserves formatting
/// attributes on the surrounding text automatically.
///
/// `nonisolated`: pure functions, run on the cooperative pool by Smart Cleanup analysis and on the main actor by the editor.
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

    // MARK: - Smart Cleanup Types

    /// Where a detected artifact appears in the page text
    enum LinePosition: Equatable, Sendable {
        case firstLine
        case lastLine
    }

    /// A detected page number at the top or bottom of a page's text
    struct PageNumberDetection: Equatable, Sendable {
        let pageNumber: Int
        let detectedNumber: Int
        let numberText: String       // exact text of the number for token-level removal (e.g., "42", "1,234")
        let lineText: String
        let normalizedLine: String
        let position: LinePosition
    }

    /// A detected section header that repeats across a contiguous run of pages
    struct SectionHeaderDetection: Equatable, Sendable {
        let headerText: String
        let displayText: String
        let pageRange: ClosedRange<Int>
        /// The pages that really have this header, which in a book with alternating headers is only some of the range. Removing it goes by this list, never by `pageRange`, or it would edit pages that merely lie in between.
        let affectedPages: [Int]
    }

    /// A group of consecutive integers detected across adjacent project pages
    struct ConsecutiveNumberGroup: Equatable, Sendable {
        let numbers: [Int]                  // consecutive values in order
        let pageMapping: [Int: [String]]    // project page → number texts found on that page
        let pageRange: ClosedRange<Int>     // span of project pages
    }

    /// Complete result of analyzing a document for cleanup candidates
    struct SmartCleanupResult: Sendable {
        let pageNumbers: [PageNumberDetection]
        let sectionHeaders: [SectionHeaderDetection]
        let consecutiveNumbers: [ConsecutiveNumberGroup]
        let totalPages: Int

        var isEmpty: Bool {
            pageNumbers.isEmpty && sectionHeaders.isEmpty && consecutiveNumbers.isEmpty
        }
    }

    /// A concrete cleanup action the user can take
    enum CleanupOption: Identifiable, Equatable, Sendable {
        case removePageNumber(detection: PageNumberDetection)
        case removeSectionHeaderFromPage(header: SectionHeaderDetection, pageNumber: Int)
        case removeSectionHeaderFromRange(header: SectionHeaderDetection)
        case removeConsecutiveNumbers(group: ConsecutiveNumberGroup, pageNumber: Int)
        case removeConsecutiveNumbersFromRange(group: ConsecutiveNumberGroup)
        case removeAllPageNumbers(detections: [PageNumberDetection], consecutiveGroups: [ConsecutiveNumberGroup])

        var id: String {
            switch self {
            case .removePageNumber(let d):
                "pn-\(d.pageNumber)-\(d.detectedNumber)"
            case .removeSectionHeaderFromPage(let h, let p):
                "sh-page-\(p)-\(h.headerText)"
            case .removeSectionHeaderFromRange(let h):
                "sh-range-\(h.pageRange.lowerBound)-\(h.pageRange.upperBound)-\(h.headerText)"
            case .removeConsecutiveNumbers(let g, let p):
                "cn-page-\(p)-\(g.numbers.first ?? 0)"
            case .removeConsecutiveNumbersFromRange(let g):
                "cn-range-\(g.pageRange.lowerBound)-\(g.pageRange.upperBound)"
            case .removeAllPageNumbers:
                "all-pn"
            }
        }

        var label: String {
            switch self {
            case .removePageNumber(let d):
                return String(localized: "Remove page number (\(d.detectedNumber)) from this page")
            case .removeSectionHeaderFromPage(let h, _):
                return String(localized: "Remove \"\(h.displayText)\" from this page")
            case .removeSectionHeaderFromRange(let h):
                return String(localized: "Remove \"\(h.displayText)\" from pages \(h.pageRange.lowerBound)–\(h.pageRange.upperBound)")
            case .removeConsecutiveNumbers(let g, let p):
                let texts = g.pageMapping[p] ?? []
                let joined = texts.joined(separator: ", ")
                return String(localized: "Remove \(joined) from this page")
            case .removeConsecutiveNumbersFromRange(let g):
                return String(localized: "Remove consecutive page numbers from pages \(g.pageRange.lowerBound)–\(g.pageRange.upperBound)")
            case .removeAllPageNumbers:
                return String(localized: "Remove detected page numbers from the entire document")
            }
        }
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

    // MARK: - Page Number Detection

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

    // MARK: - String Helpers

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

    /// Maps commonly confused digit-letter characters to canonical forms for OCR-variant matching.
    /// Applied after normalize() to group visually similar strings.
    static func ocrNormalize(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: "1", with: "l")
        result = result.replacingOccurrences(of: "0", with: "o")
        return result
    }

    /// Computes the Levenshtein edit distance between two strings.
    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a)
        let b = Array(b)
        let m = a.count
        let n = b.count

        if m == 0 { return n }
        if n == 0 { return m }

        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)

        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                if a[i - 1] == b[j - 1] {
                    curr[j] = prev[j - 1]
                } else {
                    curr[j] = 1 + min(prev[j], curr[j - 1], prev[j - 1])
                }
            }
            (prev, curr) = (curr, prev)
        }

        return prev[n]
    }

    /// Maximum allowed edit distance for fuzzy section header matching, scaled by string length.
    private static func maxEditDistance(for length: Int) -> Int {
        length >= 5 ? 2 : 1
    }

    /// Which characters a string contains, as 64 bits (one bit per character, by its first scalar modulo 64). One edit — an insertion, a deletion, or a substitution — can change at most two of these bits, so two strings within edit distance `k` have signatures differing in at most `2k` bits. Two characters sharing a bit only ever makes signatures look *more* alike, so the test never rejects a real match.
    static func characterSignature(_ characters: [Character]) -> UInt64 {
        var signature: UInt64 = 0
        for character in characters {
            let scalar = character.unicodeScalars.first?.value ?? 0
            signature |= 1 << UInt64(scalar % 64)
        }
        return signature
    }

    /// Answers "is the edit distance between two strings at most `limit`?" — the only question header grouping asks — without computing the distance.
    ///
    /// Same answer as `editDistance(a, b) <= limit`, always; it just stops as soon as the answer is known. Grouping compares every distinct line of a document with every other one, so for a 500-page book this runs on the order of a hundred million times: the full distance (a whole table per pair, plus a `String` → `Array` conversion per call) made that take many minutes, which is what froze the app while it waited to name a long project.
    /// - Lengths differing by more than `limit` can't be within it.
    /// - Only the diagonal band of the table within `limit` of the main diagonal can hold a value ≤ `limit`, so only that band is filled.
    /// - Row minima never decrease, so once a row's minimum exceeds `limit` the answer is no.
    /// The two scratch rows are reused across calls (allocating per pair costs more than the comparison).
    struct BoundedEditDistance {
        private var previous: [Int] = []
        private var current: [Int] = []

        mutating func isWithin(_ limit: Int, _ a: [Character], _ b: [Character]) -> Bool {
            let m = a.count
            let n = b.count
            if abs(m - n) > limit { return false }
            if m == 0 || n == 0 { return max(m, n) <= limit }

            let beyond = limit + 1 // stands for "more than the limit"; cells never need a larger value
            if previous.count < n + 1 {
                previous = [Int](repeating: beyond, count: n + 1)
                current = [Int](repeating: beyond, count: n + 1)
            }
            for j in 0...n { previous[j] = j <= limit ? j : beyond }

            for i in 1...m {
                let low = max(1, i - limit)
                let high = min(n, i + limit)
                current[low - 1] = (low == 1 && i <= limit) ? i : beyond
                var rowMinimum = current[low - 1]
                for j in low...high {
                    let value = a[i - 1] == b[j - 1]
                        ? previous[j - 1]
                        : 1 + min(previous[j], current[j - 1], previous[j - 1])
                    current[j] = min(value, beyond)
                    if current[j] < rowMinimum { rowMinimum = current[j] }
                }
                // The cell just past the band is read by the next row as "previous"; it must not hold a stale value.
                if high < n { current[high + 1] = beyond }
                if rowMinimum > limit { return false }
                swap(&previous, &current)
            }
            return previous[n] <= limit
        }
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

    // MARK: - Analysis

    /// Analyzes a document's text cache for removable artifacts (page numbers and section headers).
    static func analyzeForSmartCleanup(cache: TextExportCache) -> SmartCleanupResult {
        let sortedEntries = cache.pages.sorted { $0.pageNumber < $1.pageNumber }
        guard !sortedEntries.isEmpty else {
            return SmartCleanupResult(pageNumbers: [], sectionHeaders: [], consecutiveNumbers: [], totalPages: 0)
        }

        // Detect page numbers (standalone patterns AND mixed header+number lines) on the first and last non-empty line of each page
        var pageNumberDetections: [PageNumberDetection] = []
        for entry in sortedEntries {
            let nonEmptyLines = entry.plainText
                .components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

            if let firstLine = nonEmptyLines.first,
               let detection = detectPageNumber(in: firstLine, position: .firstLine, pageNumber: entry.pageNumber) {
                pageNumberDetections.append(detection)
            }
            // The last line only counts when the page has more than one line
            if nonEmptyLines.count > 1, let lastLine = nonEmptyLines.last,
               let detection = detectPageNumber(in: lastLine, position: .lastLine, pageNumber: entry.pageNumber) {
                pageNumberDetections.append(detection)
            }
        }

        // Detect section headers
        let sectionHeaders = detectSectionHeaders(entries: sortedEntries)

        // Detect consecutive numbers anywhere in text
        let consecutiveNumbers = detectConsecutiveNumbers(entries: sortedEntries)

        return SmartCleanupResult(
            pageNumbers: pageNumberDetections,
            sectionHeaders: sectionHeaders,
            consecutiveNumbers: consecutiveNumbers,
            totalPages: sortedEntries.count
        )
    }

    /// Detects a page number on one line: either a standalone pattern (`42`, `Page 42`, `- 42 -`) or a number at the edge of a mixed header line (`Chapter 1    42`).
    static func detectPageNumber(in line: String, position: LinePosition, pageNumber: Int) -> PageNumberDetection? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let normalized = normalize(trimmed)

        if let result = extractPageNumber(from: trimmed) {
            return PageNumberDetection(
                pageNumber: pageNumber,
                detectedNumber: result.number,
                numberText: result.numberText,
                lineText: trimmed,
                normalizedLine: normalized,
                position: position
            )
        }

        let decomposed = decomposeHeaderLine(normalized)
        guard let number = decomposed.pageNumber, !decomposed.coreText.isEmpty else { return nil }

        // The exact edge token, so removal matches the text as written (e.g., "1,234")
        let tokens = normalized.split(separator: " ").map(String.init)
        let numberText = tokens.last.flatMap { parseNumericToken($0) != nil ? $0 : nil }
            ?? tokens.first.flatMap { parseNumericToken($0) != nil ? $0 : nil }
            ?? String(number)
        return PageNumberDetection(
            pageNumber: pageNumber,
            detectedNumber: number,
            numberText: numberText,
            lineText: trimmed,
            normalizedLine: normalized,
            position: position
        )
    }

    /// Finds near-contiguous runs of 2+ pages sharing the same text anywhere in their non-empty lines.
    /// Uses OCR-aware fuzzy matching: applies digit-letter normalization, then merges groups within
    /// edit distance ≤ 2. Displays the most common text variant in the UI.
    /// Lines must be at least 3 characters (after normalization) to avoid false positives on short OCR artifacts.
    private static func detectSectionHeaders(entries: [PageCacheEntry]) -> [SectionHeaderDetection] {
        // Phase 1: Extract candidate lines and group by OCR-normalized core text
        struct Occurrence {
            let pageNumber: Int
            let coreText: String     // raw normalized core text (for removal matching)
            let displayText: String  // for UI display
        }

        // Key: OCR-normalized core text, Value: occurrences
        var lineOccurrences: [String: [Occurrence]] = [:]

        for entry in entries {
            let plainText = entry.plainText
            let lines = plainText.components(separatedBy: .newlines)
            let allNonEmpty = lines
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

            // Collect all non-empty lines (deduplicated — same line appearing multiple times on a page counts once)
            var seenLines: Set<String> = []
            var candidateLines: [String] = []
            for line in allNonEmpty {
                if seenLines.insert(line).inserted {
                    candidateLines.append(line)
                }
            }

            for line in candidateLines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let normalized = normalize(trimmed)

                // Skip lines that are purely a page number pattern
                if extractPageNumber(from: trimmed)?.number != nil { continue }

                // Decompose to get core text (without trailing/leading number)
                let decomposed = decomposeHeaderLine(normalized)
                let coreText = decomposed.coreText.isEmpty ? normalized : decomposed.coreText

                // Skip very short core texts
                guard coreText.count >= 3 else { continue }

                // Display the core text (without its page number) when the line carried one
                let displayCore = decomposed.pageNumber != nil && !decomposed.coreText.isEmpty ? decomposed.coreText : trimmed

                let ocrKey = ocrNormalize(coreText)
                lineOccurrences[ocrKey, default: []].append(
                    Occurrence(pageNumber: entry.pageNumber, coreText: coreText, displayText: displayCore)
                )
            }
        }

        // Phase 2: Merge groups whose OCR-normalized keys are within edit distance threshold
        let keys = Array(lineOccurrences.keys)
        var mergedGroups: [[String]] = []

        // Sort by occurrence count (most common first becomes canonical)
        let sortedKeys = keys.sorted { (lineOccurrences[$0]?.count ?? 0) > (lineOccurrences[$1]?.count ?? 0) }

        // Every distinct line is compared with every other, so this loop is the hot path of the whole analysis (see `BoundedEditDistance`): characters are extracted once, "already grouped" is a flag per index rather than a string-set lookup, and the comparison stops as early as it can. The grouping itself is unchanged.
        let characters = sortedKeys.map(Array.init)
        let lengths = characters.map(\.count)
        let signatures = characters.map(characterSignature)
        var isAssigned = [Bool](repeating: false, count: sortedKeys.count)
        var distance = BoundedEditDistance()

        for index in sortedKeys.indices where !isAssigned[index] {
            var group = [sortedKeys[index]]
            isAssigned[index] = true
            let length = lengths[index]
            let signature = signatures[index]

            for other in sortedKeys.indices where !isAssigned[other] {
                let otherLength = lengths[other]
                let maxAllowed = maxEditDistance(for: min(length, otherLength))
                // Two necessary conditions that cost almost nothing and rule out nearly every pair of unrelated lines: the lengths can differ by at most the limit, and each edit changes which characters are present by at most two.
                guard abs(length - otherLength) <= maxAllowed,
                      (signature ^ signatures[other]).nonzeroBitCount <= 2 * maxAllowed else { continue }
                if distance.isWithin(maxAllowed, characters[index], characters[other]) {
                    group.append(sortedKeys[other])
                    isAssigned[other] = true
                }
            }

            mergedGroups.append(group)
        }

        // Build merged occurrences with most common text variants
        struct MergedGroup {
            let headerText: String   // most common coreText for removal matching
            let displayText: String  // most common display variant
            let occurrences: [(pageNumber: Int, displayText: String)]
        }

        var merged: [MergedGroup] = []
        for group in mergedGroups {
            var allOccurrences: [Occurrence] = []
            for key in group {
                allOccurrences.append(contentsOf: lineOccurrences[key] ?? [])
            }

            guard allOccurrences.count >= 2 else { continue }

            // Most common coreText variant (for removal matching)
            let coreTextCounts = Dictionary(grouping: allOccurrences, by: { $0.coreText })
                .mapValues { $0.count }
            let bestCoreText = coreTextCounts.max(by: { $0.value < $1.value })!.key

            // Most common display variant (for UI)
            let displayCounts = Dictionary(grouping: allOccurrences, by: { $0.displayText })
                .mapValues { $0.count }
            let bestDisplay = displayCounts.max(by: { $0.value < $1.value })!.key

            merged.append(MergedGroup(
                headerText: bestCoreText,
                displayText: bestDisplay,
                occurrences: allOccurrences.map { (pageNumber: $0.pageNumber, displayText: $0.displayText) }
            ))
        }

        // Phase 3: Find near-contiguous runs of 2+ pages
        var detections: [SectionHeaderDetection] = []

        for group in merged {
            let sorted = group.occurrences.sorted { $0.pageNumber < $1.pageNumber }

            var runStart = 0
            for i in 1...sorted.count {
                // Up to five pages apart is still one run: books alternate their headers (the chapter's number on the left, its title on the right), and here and there a page has none or it was misread.
                let isNearContiguous = i < sorted.count &&
                    sorted[i].pageNumber <= sorted[i - 1].pageNumber + 5

                if !isNearContiguous {
                    let runLength = i - runStart
                    if runLength >= 2 {
                        let startPage = sorted[runStart].pageNumber
                        let endPage = sorted[i - 1].pageNumber
                        let affectedPages = (runStart..<i).map { sorted[$0].pageNumber }

                        detections.append(SectionHeaderDetection(
                            headerText: group.headerText,
                            displayText: group.displayText,
                            pageRange: startPage...endPage,
                            affectedPages: affectedPages
                        ))
                    }
                    runStart = i
                }
            }
        }

        return detections
    }

    // MARK: - Consecutive Number Detection

    /// Extracts all standalone numeric tokens from text, excluding the first and last non-empty lines
    /// (those are handled by the existing first/last line page number detection).
    private static func extractStandaloneNumbers(from plainText: String) -> [(value: Int, text: String)] {
        let lines = plainText.components(separatedBy: .newlines)
        let nonEmptyLines = lines.enumerated().filter {
            !$0.element.trimmingCharacters(in: .whitespaces).isEmpty
        }

        // Skip first and last non-empty lines
        guard nonEmptyLines.count > 2 else { return [] }
        let interiorIndices = Set(nonEmptyLines.dropFirst().dropLast().map { $0.offset })

        var results: [(value: Int, text: String)] = []
        for (lineIndex, line) in lines.enumerated() {
            guard interiorIndices.contains(lineIndex) else { continue }

            let tokens = line.split(whereSeparator: { $0.isWhitespace })
            for token in tokens {
                // Strip leading/trailing non-digit characters (punctuation)
                var stripped = String(token)
                while let first = stripped.first, !first.isNumber {
                    stripped.removeFirst()
                }
                while let last = stripped.last, !last.isNumber {
                    stripped.removeLast()
                }
                guard !stripped.isEmpty else { continue }

                if let value = parseNumericToken(stripped) {
                    results.append((value: value, text: stripped))
                }
            }
        }

        return results
    }

    /// Detects consecutive number series that span adjacent project pages.
    /// Only numbers found in interior lines (not first/last) are considered.
    /// Each number must have at least one adjacent project page with a number from the same consecutive run.
    private static func detectConsecutiveNumbers(entries: [PageCacheEntry]) -> [ConsecutiveNumberGroup] {
        // Step 1: Extract standalone numbers from each page's interior text
        // Key: number value, Value: [(projectPage, numberText)]
        var valueToOccurrences: [Int: [(page: Int, text: String)]] = [:]

        for entry in entries {
            let numbers = extractStandaloneNumbers(from: entry.plainText)
            for num in numbers {
                valueToOccurrences[num.value, default: []].append((page: entry.pageNumber, text: num.text))
            }
        }

        guard !valueToOccurrences.isEmpty else { return [] }

        // Step 2: Find maximal consecutive integer runs
        let allValues = valueToOccurrences.keys.sorted()
        var runs: [[Int]] = []
        var currentRun: [Int] = []

        for value in allValues {
            if let last = currentRun.last, value == last + 1 {
                currentRun.append(value)
            } else {
                if currentRun.count >= 2 {
                    runs.append(currentRun)
                }
                currentRun = [value]
            }
        }
        if currentRun.count >= 2 {
            runs.append(currentRun)
        }

        // Step 3: For each run, verify cross-page adjacency and build groups
        var groups: [ConsecutiveNumberGroup] = []

        for run in runs {
            // Build set of pages that have numbers in this run
            var pagesInRun: Set<Int> = []
            for value in run {
                if let occurrences = valueToOccurrences[value] {
                    for occ in occurrences {
                        pagesInRun.insert(occ.page)
                    }
                }
            }

            // For each (value, page), check if an adjacent page also has a number in this run
            var validPairs: [(value: Int, page: Int, text: String)] = []
            for value in run {
                guard let occurrences = valueToOccurrences[value] else { continue }
                for occ in occurrences {
                    let hasAdjacentPage = pagesInRun.contains(occ.page - 1) || pagesInRun.contains(occ.page + 1)
                    if hasAdjacentPage {
                        validPairs.append((value: value, page: occ.page, text: occ.text))
                    }
                }
            }

            guard !validPairs.isEmpty else { continue }

            // Must span at least 2 different project pages
            let uniquePages = Set(validPairs.map { $0.page })
            guard uniquePages.count >= 2 else { continue }

            // Build the group
            let sortedValues = Set(validPairs.map { $0.value }).sorted()
            var pageMapping: [Int: [String]] = [:]
            for pair in validPairs {
                pageMapping[pair.page, default: []].append(pair.text)
            }

            let sortedPages = uniquePages.sorted()
            groups.append(ConsecutiveNumberGroup(
                numbers: sortedValues,
                pageMapping: pageMapping,
                pageRange: sortedPages.first!...sortedPages.last!
            ))
        }

        return groups
    }

    // MARK: - Building Options

    /// Builds the cleanup options relevant to a specific page from the analysis result.
    static func buildOptions(
        from result: SmartCleanupResult,
        forPageNumber pageNumber: Int
    ) -> [CleanupOption] {
        var options: [CleanupOption] = []

        // Per-page page number removal (first/last line)
        let pageNumDetections = result.pageNumbers.filter { $0.pageNumber == pageNumber }
        for detection in pageNumDetections {
            options.append(.removePageNumber(detection: detection))
        }

        // Per-page and per-range section header removal (no document-wide option: there was one, and it took out too much that wasn't a header.)
        let relevantHeaders = result.sectionHeaders.filter { $0.pageRange.contains(pageNumber) }
        for header in relevantHeaders {
            options.append(.removeSectionHeaderFromPage(header: header, pageNumber: pageNumber))
            if header.pageRange.count > 1 {
                options.append(.removeSectionHeaderFromRange(header: header))
            }
        }

        // Per-page and per-range consecutive number removal
        // Collect first/last line detected numbers on this page for deduplication
        let firstLastNumbers = Set(pageNumDetections.map { $0.detectedNumber })
        let relevantGroups = result.consecutiveNumbers.filter { $0.pageMapping[pageNumber] != nil }
        for group in relevantGroups {
            // Filter out numbers already covered by first/last line detection
            let pageTexts = group.pageMapping[pageNumber] ?? []
            let dedupedTexts = pageTexts.filter { text in
                guard let value = parseNumericToken(text) else { return true }
                return !firstLastNumbers.contains(value)
            }
            if !dedupedTexts.isEmpty {
                // Build a filtered group with only the deduped texts for this page
                var filteredMapping = group.pageMapping
                filteredMapping[pageNumber] = dedupedTexts
                let filteredGroup = ConsecutiveNumberGroup(
                    numbers: group.numbers,
                    pageMapping: filteredMapping,
                    pageRange: group.pageRange
                )
                options.append(.removeConsecutiveNumbers(group: filteredGroup, pageNumber: pageNumber))
            }
            // Range option uses the full group (includes all pages)
            if group.pageMapping.count > 1 {
                options.append(.removeConsecutiveNumbersFromRange(group: group))
            }
        }

        // Document-wide page number option (includes both first/last line AND consecutive)
        let hasPageNumbers = result.pageNumbers.count >= 2
        let hasConsecutive = !result.consecutiveNumbers.isEmpty
        if hasPageNumbers || hasConsecutive {
            options.append(.removeAllPageNumbers(
                detections: result.pageNumbers,
                consecutiveGroups: result.consecutiveNumbers
            ))
        }

        return options
    }

    // MARK: - Page Number Token Removal

    /// Which lines of a page a number to remove may be on. A detection says *where* it saw the number — the page's first line, its last, or the text in between — and removal has to look there and nowhere else: the same digits very often occur in the body as well ("There were 42 soldiers…" on the page numbered 42), and taking the first match on the page deleted the body's number and left the page number standing.
    enum PageNumberScope: Equatable, Sendable {
        /// The first non-empty line (a page number or running header at the top).
        case firstLine
        /// The last non-empty line.
        case lastLine
        /// Every non-empty line between those two — where `detectConsecutiveNumbers` looks.
        case interior
        /// Any line: for callers that have nothing but the number.
        case anywhere
    }

    /// A page number to remove: its text as written ("42", "1,234") and where on the page it was detected.
    struct PageNumberToken: Equatable, Sendable {
        let text: String
        let scope: PageNumberScope

        init(_ text: String, scope: PageNumberScope = .anywhere) {
            self.text = text
            self.scope = scope
        }
    }

    /// Removes a page number from an attributed string, in place — see `removalRange(forPageNumberToken:in:scope:)` for what exactly goes.
    /// Deleting a range from `NSMutableAttributedString` preserves surrounding formatting.
    static func removePageNumberToken(_ numberText: String, in text: NSMutableAttributedString, scope: PageNumberScope = .anywhere) {
        guard let range = removalRange(forPageNumberToken: numberText, in: text.string, scope: scope) else { return }
        text.deleteCharacters(in: range)
    }

    static func removePageNumberToken(_ token: PageNumberToken, in text: NSMutableAttributedString) {
        removePageNumberToken(token.text, in: text, scope: token.scope)
    }

    /// The range to delete for a page number: the first standalone occurrence of `numberText` (not part of a longer number) on the lines `scope` allows. `nil` when it isn't there.
    ///
    /// - **The whole line goes** — with its line break — when the line *is* a page number: the digits alone, or one of the forms the detector recognizes ("Page 42", "p. 42", "- 42 -"). Removing only the digits from those left "Page", "p.", and "- -" behind.
    /// - **Only the number goes**, with the spaces before it (or, at the start of a line, after it), when it shares its line with other text: "Chapter 1    42" → "Chapter 1".
    ///
    /// Everything is measured in UTF-16 units on `NSString` line ranges, which is what the attributed string is edited in and which count a "\r\n" the same way everywhere.
    static func removalRange(forPageNumberToken numberText: String, in plainText: String, scope: PageNumberScope = .anywhere) -> NSRange? {
        guard !plainText.isEmpty, !numberText.isEmpty else { return nil }
        let string = plainText as NSString
        let lines = textLines(of: string)

        for index in lineIndices(for: scope, in: lines, of: string) {
            let line = lines[index].content
            guard let token = standaloneTokenRange(numberText, in: string, within: line) else { continue }

            let before = string.substring(with: NSRange(location: line.location, length: token.location - line.location))
            let after = string.substring(with: NSRange(location: NSMaxRange(token), length: NSMaxRange(line) - NSMaxRange(token)))
            let isPageNumberLine = extractPageNumber(from: string.substring(with: line))?.numberText == numberText
            if isPageNumberLine || isBlank(before + after) {
                return wholeLineRange(at: index, in: lines)
            }

            // The number shares its line: take it with the spaces before it, or — at the start of the line — the spaces after it.
            var start = token.location
            var end = NSMaxRange(token)
            while start > line.location, isSpaceOrTab(string.character(at: start - 1)) { start -= 1 }
            if start == token.location {
                while end < NSMaxRange(line), isSpaceOrTab(string.character(at: end)) { end += 1 }
            }
            return NSRange(location: start, length: end - start)
        }
        return nil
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

    /// Nothing but whitespace — or an inline attachment's placeholder, which the analysis never sees (it reads the plain-text mirror, where placeholders are stripped).
    private static func isBlank(_ text: String) -> Bool {
        text.allSatisfy { $0.isWhitespace || $0 == "\u{FFFC}" }
    }

    private static func isSpaceOrTab(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x09
    }

    private static func isNumberOrComma(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return scalar == "," || scalar.properties.numericType != nil
    }

    /// The lines a scope allows, in the order they should be tried.
    private static func lineIndices(for scope: PageNumberScope, in lines: [TextLine], of string: NSString) -> [Int] {
        if scope == .anywhere { return Array(lines.indices) }
        let nonEmpty = lines.indices.filter { !isBlank(string.substring(with: lines[$0].content)) }
        switch scope {
        case .firstLine: return Array(nonEmpty.prefix(1))
        case .lastLine: return Array(nonEmpty.suffix(1))
        case .interior: return Array(nonEmpty.dropFirst().dropLast())
        case .anywhere: return Array(lines.indices)
        }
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

    /// The first occurrence of `token` inside `range` that isn't part of a longer number: the characters on either side are neither digits nor commas.
    private static func standaloneTokenRange(_ token: String, in string: NSString, within range: NSRange) -> NSRange? {
        var search = range
        while search.length > 0 {
            let found = string.range(of: token, options: .literal, range: search)
            guard found.location != NSNotFound, found.length > 0 else { return nil }

            let beforeOK = found.location == 0 || !isNumberOrComma(string.character(at: found.location - 1))
            let afterOK = NSMaxRange(found) == string.length || !isNumberOrComma(string.character(at: NSMaxRange(found)))
            if beforeOK && afterOK { return found }

            // Move past this match
            let next = found.location + 1
            search = NSRange(location: next, length: NSMaxRange(range) - next)
        }
        return nil
    }

    // MARK: - Line Removal

    /// Removes the first line whose content matches `normalizedTarget`, in place.
    /// Removes the entire line including its newline character.
    /// Preserves all formatting attributes on surrounding text.
    static func removeLine(
        matching normalizedTarget: String,
        in text: NSMutableAttributedString,
        stripNumbers: Bool = false
    ) {
        guard let range = lineRemovalRange(matching: normalizedTarget, in: text.string, stripNumbers: stripNumbers) else { return }
        text.deleteCharacters(in: range)
    }

    /// Computes the removal range (line + line break) for the first line matching `normalizedTarget`.
    ///
    /// When `stripNumbers` is true, uses OCR-aware fuzzy matching: strips trailing/leading page numbers,
    /// applies OCR normalization (digit-letter confusions), and allows edit distance ≤ 2.
    ///
    /// Lines come from `textLines(of:)`. (They used to come from splitting on "\n" and adding up `Character` counts — but a "\r\n" is *one* `Character` and the split leaves its "\r" on the line, so every CRLF before the match pushed the range one further off and a neighboring piece of text was deleted instead.)
    static func lineRemovalRange(
        matching normalizedTarget: String,
        in plainText: String,
        stripNumbers: Bool = false
    ) -> NSRange? {
        let string = plainText as NSString
        let lines = textLines(of: string)

        // Pre-compute OCR-normalized target for fuzzy matching
        let ocrTarget = stripNumbers ? ocrNormalize(normalizedTarget) : ""

        for (index, line) in lines.enumerated() {
            let normalizedLine = normalize(string.substring(with: line.content))

            let isMatch: Bool
            if stripNumbers {
                let decomposed = decomposeHeaderLine(normalizedLine)
                let coreText = decomposed.coreText.isEmpty ? normalizedLine : decomposed.coreText
                let compareText = ocrNormalize(coreText)
                let maxAllowed = maxEditDistance(for: min(compareText.count, ocrTarget.count))
                isMatch = editDistance(compareText, ocrTarget) <= maxAllowed
            } else {
                isMatch = normalizedLine == normalizedTarget
            }

            if isMatch {
                return wholeLineRange(at: index, in: lines)
            }
        }

        // No match found
        return nil
    }
}
