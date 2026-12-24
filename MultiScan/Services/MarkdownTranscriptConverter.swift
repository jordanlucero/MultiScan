//
//  MarkdownTranscriptConverter.swift
//  MultiScan
//
//  Turns a transformer OCR engine's page-by-page **markdown** into the `NSAttributedString` MultiScan stores (storage font, bold/italic traits, heading sizes, inline table attachments) — the bridge between "a model wrote markdown" and "TextKit 2 + RTF/RTFD + the export cache expect attributed text".
//
//  ## Approach
//  Foundation's `AttributedString(markdown:options:)` with `.full` interpreted syntax parses GitHub-flavored markdown and annotates runs with
//  - `inlinePresentationIntent` (emphasis, strong, code, strikethrough) and
//  - `presentationIntent` — the *block* structure: `.header(level:)`, `.paragraph`, `.listItem(ordinal:)` inside `.orderedList`/`.unorderedList`, `.blockQuote`, `.codeBlock`, `.thematicBreak`, and `.table(columns:)` / `.tableRow(rowIndex:)` / `.tableCell(columnIndex:)`.
//  The parser gives runs, not a tree, so the converter walks runs in order, groups consecutive runs that share a block identity, and emits:
//  - headings → `PageTextStyle.headingFont(level:)` on the storage font (bold + scaled; survives RTF and both normalization passes);
//  - list items → a `•` / `1.` prefix (RTF list markers are not portable across the two platforms' text systems, and OCR'd lists are read, not restructured). The number is the one that was written, taken from the source line: the parser counts up from the first item's, which made footnotes 12, 14, 18 into 12, 13, 14 and "3)" into "3.";
//  - tables → one `TextTableModel` attachment per table (`InlineAttachments.makeTableAttachment`), rendered by `TableAttachmentViewProvider`;
//  - everything else → paragraphs separated by a single newline, matching how Vision's transcript already reads.
//
//  ## What the parser would drop
//  Markdown has syntax that prints nothing, and a model writing out a page doesn't mean it: a table cell beyond the header's last, a line that reads as a link definition (`[1]: Smith`), a list number with nothing after it. The parser discards these without a word, so `prepared(_:)` rewrites them first into markdown that keeps them. Where that takes breaking up a piece of syntax it uses `syntaxBreaker`, a character that is taken out again after parsing, and not a backslash: inside raw HTML (`<table>`, `<center>`) and code a backslash is text and stayed on the page.
//  The HTML that models use where markdown has no notation (`<br>`, `<sup>`, `<sub>`, `<b>`…) is turned into text by `resolvingHTML`; any other tag stays as it is, since it may be what the page says.
//
//  Inline markdown that the parser rejects (unbalanced emphasis, stray pipes) degrades gracefully: `AttributedString(markdown:)` throws only on malformed input, and the converter then falls back to the raw text on the storage font so a page is never lost.
//
//  `nonisolated`: runs inside the `@concurrent` OCR stage.
//

import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

nonisolated enum MarkdownTranscriptConverter {

    /// Converts `markdown` to storage-font attributed text. Never throws; malformed markdown becomes plain text.
    static func attributedString(fromMarkdown markdown: String) -> NSAttributedString {
        let cleaned = stripOuterCodeFence(markdown).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return NSAttributedString() }

        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .full
        options.failurePolicy = .returnPartiallyParsedIfPossible
        // For the list numbers as written (`marker(before:in:)`).
        options.appliesSourcePositionAttributes = true

        let source = prepared(cleaned)
        guard let parsed = try? AttributedString(markdown: source.joined(separator: "\n"), options: options) else {
            return NSAttributedString(string: cleaned, attributes: [.font: PageTextStyle.storageFont])
        }
        return build(from: parsed, source: source)
    }

    /// Markdown-based engines often wrap the whole answer in ```markdown … ``` despite instructions. Removes exactly one such fence — by the transcriber's rule (`ModelTranscriber.strippingOuterCodeFence`), which leaves a page that *is* a code listing alone. A looser rule here undid that care on the very next step.
    static func stripOuterCodeFence(_ text: String) -> String {
        ModelTranscriber.strippingOuterCodeFence(text)
    }

    // MARK: - Before parsing

    /// Put into the markdown to keep a piece of it from being read as syntax, and taken out of whatever the parser makes of it (`build`). A private-use character: no page is written with it.
    private static let syntaxBreaker = "\u{F8F0}"

    /// `line` split into what puts it inside a list or a quote (indentation, `>`, list markers) and the rest.
    private static func splittingContainers(_ line: String) -> (containers: Substring, content: Substring) {
        let containers = line.prefixMatch(of: /(?:[ \t]*(?:>|[-*+](?=[ \t])|[0-9]{1,9}[.)](?=[ \t])))*[ \t]*/)?.output ?? ""
        return (containers, line[containers.endIndex...])
    }

    /// The lines of `markdown`, with what the parser would drop written so that it doesn't (see the file comment). Code fences are left alone.
    private static func prepared(_ markdown: String) -> [String] {
        var lines = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        /// The fence the current line is inside: what closes it is a line of nothing but at least as many of the same character.
        var fence: Substring?

        for index in lines.indices {
            let (containers, rest) = splittingContainers(lines[index])
            let content = rest.trimmingCharacters(in: .whitespaces)

            if let marker = content.prefixMatch(of: /`{3,}(?=[^`]*$)|~{3,}/)?.output {
                if let open = fence {
                    if marker == content[...], marker.first == open.first, marker.count >= open.count { fence = nil }
                } else {
                    fence = marker
                }
                continue
            }
            guard fence == nil else { continue }

            // A line break on a line of its own opens a block of raw HTML, and the text under it was then taken for HTML too.
            if content.wholeMatch(of: /(?:<br\s*\/?>\s*)+/.ignoresCase()) != nil {
                lines[index] = ""
                continue
            }

            if content.prefixMatch(of: /\[[^\]]+\]:/) != nil {
                // "[1]: Smith" defines a link, and definitions print nothing.
                lines[index] = containers + syntaxBreaker + rest
            } else if content.isEmpty || content.wholeMatch(of: /[0-9]{1,9}[.)]/) != nil,
                      let number = lines[index].wholeMatch(of: /(.*[0-9])([.)])[ \t]*/)?.output {
                // A number alone, with or without a space after it, is a list item with no text, which has no run to print the number in front of.
                lines[index] = number.1 + syntaxBreaker + number.2
            }

            if index + 1 < lines.endIndex { widenTable(at: index, in: &lines) }
        }
        return lines
    }

    /// When a table starts at `index`, makes its header and delimiter rows as wide as its widest row. The header decides how many columns a table has, and cells beyond them are dropped — a printed heading that spans two columns is one cell in the header.
    private static func widenTable(at index: Int, in lines: inout [String]) {
        guard lines[index].contains("|"), lines[index + 1].contains("|") else { return }
        let delimiter = splittingContainers(lines[index + 1]).content
        guard delimiter.contains("|"),
              delimiter.wholeMatch(of: /\|?[ \t]*:?-+:?[ \t]*(?:\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*/) != nil,
              splittingContainers(lines[index]).content.contains("|") else { return }

        let rows = lines[index...].prefix { !splittingContainers($0).content.allSatisfy(\.isWhitespace) }
        let width = rows.map { cells(in: $0).count }.max() ?? 0
        for (row, cell) in [(index, "  |"), (index + 1, " --- |")] {
            let (count, isClosed) = cells(in: lines[row])
            guard count < width else { continue }
            lines[row] += (isClosed ? "" : " |") + String(repeating: cell, count: width - count)
        }
    }

    /// How many cells a table row has, and whether its last one is closed with a pipe. An escaped pipe is text.
    private static func cells(in row: String) -> (count: Int, isClosed: Bool) {
        let content = splittingContainers(row).content.trimmingCharacters(in: .whitespaces)
        var pipes = 0
        var isEscaped = false
        var isClosed = false
        for character in content {
            isClosed = character == "|" && !isEscaped
            if isClosed { pipes += 1 }
            isEscaped = character == "\\" && !isEscaped
        }
        return (pipes + 1 - (content.hasPrefix("|") ? 1 : 0) - (isClosed ? 1 : 0), isClosed)
    }

    // MARK: - Building

    /// A block of the markdown document, reconstructed from the run annotations.
    private struct Block {
        enum Kind: Equatable {
            case paragraph
            case heading(Int)
            case listItem(ordinal: Int?)   // nil = bullet
            case blockQuote
            case codeBlock
            case thematicBreak
            case tableCell(table: Int, row: Int, column: Int)
        }
        var kind: Kind
        /// Identity of the innermost block component, so two adjacent paragraphs stay separate.
        var identity: Int
        /// Identities of the list items the block is in, the innermost first. An item can hold several blocks (two paragraphs, a paragraph and a quote); they share it.
        var listItems: [Int]
        /// The list markers on the source line in front of the block, when there are any.
        var marker: String?
        var runs: [Run]
    }

    private typealias Run = (text: String, inline: InlinePresentationIntent?)

    /// Row key under which a markdown table's header cells are collected (`PresentationIntent.Kind.tableHeaderRow` carries no index).
    private static let headerRowKey = -1

    /// - Parameter source: the lines `parsed` was made from; its source positions are about these.
    private static func build(from parsed: AttributedString, source: [String]) -> NSAttributedString {
        // Pass 1: group runs into blocks.
        var blocks: [Block] = []
        for run in parsed.runs {
            let text = String(parsed[run.range].characters).replacingOccurrences(of: syntaxBreaker, with: "")
            let intent = run.presentationIntent
            let (kind, identity, listItems) = classify(intent)
            if let last = blocks.last, last.identity == identity, last.kind == kind {
                blocks[blocks.count - 1].runs.append((text, run.inlinePresentationIntent))
            } else {
                let marker = listItems.isEmpty ? nil : run.markdownSourcePosition.flatMap { marker(before: $0, in: source) }
                blocks.append(Block(kind: kind, identity: identity, listItems: listItems, marker: marker, runs: [(text, run.inlinePresentationIntent)]))
            }
        }

        // Pass 2: emit.
        let base = PageTextStyle.storageFont
        let output = NSMutableAttributedString()
        var tableCells: [Int: [Int: [Int: String]]] = [:]   // table → row → column → text
        var pendingTableID: Int?
        /// List items whose marker has been written. An item's later blocks continue it on a line of their own, without a second "2. ".
        var markedListItems: Set<Int> = []

        /// Writes the marker of the list item `block` opens. One per item, not per block: an item of two paragraphs used to come out as two items with the same number.
        func appendMarker(of block: Block, ordinal: Int?, font: PlatformFont) {
            guard let item = block.listItems.first, !markedListItems.contains(item) else { return }
            // An enclosing item that has no marker yet starts on this very line ("3. - text"), so its marker is part of this one.
            markedListItems.formUnion(block.listItems)
            let marker = block.marker ?? ordinal.map { "\($0). " } ?? "• "
            output.append(NSAttributedString(string: marker, attributes: [.font: font]))
        }

        func flushPendingTable() {
            guard let id = pendingTableID, let rows = tableCells[id] else { pendingTableID = nil; return }
            // The header row is stored under `headerRowKey` (-1) so it sorts first whether body rows are 0- or 1-based.
            let rowIndices = rows.keys.sorted()
            let columnCount = (rows.values.flatMap { $0.keys }.max() ?? -1) + 1
            let grid: [[String]] = rowIndices.map { r in
                (0..<columnCount).map { c in rows[r]?[c] ?? "" }
            }
            let table = TextTableModel(rows: grid, hasHeaderRow: rows[headerRowKey] != nil)
            if !table.isEmpty, let attachment = InlineAttachments.makeTableAttachment(table) {
                output.append(InlineAttachments.attributedString(for: attachment, font: base))
                output.append(NSAttributedString(string: "\n", attributes: [.font: base]))
            }
            pendingTableID = nil
        }

        for block in blocks {
            if case .tableCell(let table, let row, let column) = block.kind {
                if pendingTableID != table { flushPendingTable(); pendingTableID = table }
                // A cell is one line: rows are lines wherever a table is written out as text.
                let cellText = resolvingHTML(block.runs[...], lineBreak: " ").map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                tableCells[table, default: [:]][row, default: [:]][column] = cellText
                continue
            }
            flushPendingTable()

            switch block.kind {
            case .tableCell:
                break   // collected above

            case .thematicBreak:
                output.append(NSAttributedString(string: "———\n", attributes: [.font: base]))

            case .heading(let level):
                let font = PageTextStyle.headingFont(level: level, base: base)
                appendMarker(of: block, ordinal: nil, font: font)
                output.append(inlineText(block.runs, font: font))
                output.append(NSAttributedString(string: "\n", attributes: [.font: base]))

            case .listItem(let ordinal):
                appendMarker(of: block, ordinal: ordinal, font: base)
                output.append(inlineText(block.runs, font: base))
                output.append(NSAttributedString(string: "\n", attributes: [.font: base]))

            case .blockQuote, .codeBlock, .paragraph:
                output.append(inlineText(block.runs, font: base))
                output.append(NSAttributedString(string: "\n", attributes: [.font: base]))
            }
        }
        flushPendingTable()

        // Drop the trailing newline so a page doesn't end with an empty line (Vision transcripts don't).
        if output.length > 0, output.string.hasSuffix("\n") {
            output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
        }
        return output
    }

    /// The list markers in front of `position` on its line, as written ("14. ", "3) ", "• "), or `nil` when there are none.
    private static func marker(before position: AttributedString.MarkdownSourcePosition, in source: [String]) -> String? {
        guard source.indices.contains(position.startLine - 1) else { return nil }
        // Columns are 1-based and count UTF-8 bytes; everything that can come before a marker is one byte wide.
        let line = String(decoding: source[position.startLine - 1].utf8.prefix(max(0, position.startColumn - 1)), as: UTF8.self)
        let markers = splittingContainers(line).containers.split(whereSeparator: { $0.isWhitespace || $0 == ">" })
        guard !markers.isEmpty else { return nil }
        return markers.map { $0.first?.isNumber == true ? "\($0) " : "• " }.joined()
    }

    /// Applies inline emphasis to a block's runs on `font`.
    private static func inlineText(_ runs: [Run], font: PlatformFont) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var runs = resolvingHTML(runs[...], lineBreak: "\n")
        // A `<br>` at the end of a line or of the block says what the end says already; kept, it would leave an empty line. Decided here, where the tags around it are gone ("<b>text<br></b>").
        while runs.last?.text == "\n" { runs.removeLast() }
        for (index, run) in runs.enumerated() {
            if run.text == "\n", index + 1 < runs.count, runs[index + 1].inline?.isDisjoint(with: [.softBreak, .lineBreak]) == false { continue }
            var attributes: [NSAttributedString.Key: Any] = [:]
            let inline = run.inline ?? []
            let bold = inline.contains(.stronglyEmphasized) || font.isBold
            let italic = inline.contains(.emphasized) || font.isItalic
            attributes[.font] = font.applyingTraits(bold: bold, italic: italic)
            if inline.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            // `.code` (inline code) and `.softBreak`/`.lineBreak` carry no visual mapping worth persisting; their text passes through.
            var text = run.text
            // A line break inside a paragraph stays one: a transcription's soft wraps are information (Smart Cleanup's first/last-line detection relies on them).
            if inline.contains(.softBreak) || inline.contains(.lineBreak) { text = "\n" }
            result.append(NSAttributedString(string: text, attributes: attributes))
        }
        return result
    }

    // MARK: HTML in the markdown

    /// `runs` with the HTML tags models write for want of markdown turned into what they mean: `<br>` into `lineBreak`, bold and italic into the traits, raised and lowered characters into the Unicode ones. A tag without its other half, one of another name, and `<sup>`/`<sub>` around something Unicode has no such characters for stay as they are — dropping them would turn 10³ into 103.
    private static func resolvingHTML(_ runs: ArraySlice<Run>, lineBreak: String) -> [Run] {
        guard runs.contains(where: { $0.inline?.contains(.inlineHTML) == true }) else { return Array(runs) }
        var result: [Run] = []
        var index = runs.startIndex
        while index < runs.endIndex {
            let run = runs[index]
            index += 1
            guard let name = tagName(of: run) else { result.append(run); continue }

            if name == "br" {
                result.append((lineBreak, nil))
                continue
            }

            guard ["sup", "sub", "b", "strong", "i", "em", "u"].contains(name),
                  let end = runs[index...].firstIndex(where: { tagName(of: $0) == "/" + name }) else { result.append(run); continue }
            let content = resolvingHTML(runs[index..<end], lineBreak: lineBreak)
            switch name {
            case "sup", "sub":
                let text = content.map(\.text).joined()
                if name == "sup", ["st", "nd", "rd", "th"].contains(text.lowercased()) || text.hasPrefix("[") {
                    // "1st": how it is typed, and what someone would search for. "[3]": the brackets keep it apart from the text.
                    result += content
                } else if let shifted = shifted(text, raised: name == "sup") {
                    result.append((shifted, content.first?.inline))
                } else {
                    result += [run] + content + [runs[end]]
                }
            case "b", "strong":
                result += content.map { ($0.text, ($0.inline ?? []).union(.stronglyEmphasized)) }
            case "i", "em":
                result += content.map { ($0.text, ($0.inline ?? []).union(.emphasized)) }
            default:
                result += content
            }
            index = end + 1
        }
        return result
    }

    /// The name of the tag a run is ("sup", "/sup", "br"), lowercased; `nil` for a run that isn't one.
    private static func tagName(of run: Run) -> String? {
        guard run.inline?.contains(.inlineHTML) == true,
              let match = run.text.wholeMatch(of: /<(\/?[A-Za-z][A-Za-z0-9]*)\b[^>]*>/) else { return nil }
        return match.output.1.lowercased()
    }

    /// `text` in superscript or subscript characters, or `nil` when Unicode doesn't have them all. Reference marks (`*`, `†`) and the commas between several numbers are kept as they are: they say the same on the line.
    private static func shifted(_ text: String, raised: Bool) -> String? {
        let plain = Array(raised ? "0123456789+-−–=()abcdefghijklmnoprstuvwxyz" : "0123456789+-−–=()aehijklmnoprstuvx")
        let other = Array(raised ? "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁻⁻⁼⁽⁾ᵃᵇᶜᵈᵉᶠᵍʰⁱʲᵏˡᵐⁿᵒᵖʳˢᵗᵘᵛʷˣʸᶻ" : "₀₁₂₃₄₅₆₇₈₉₊₋₋₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓ")
        var result = ""
        for character in text {
            if let index = plain.firstIndex(of: character) {
                result.append(other[index])
            } else if ", *†‡§¶".contains(character) {
                result.append(character)
            } else {
                return nil
            }
        }
        return result
    }

    // MARK: Block structure

    /// Maps a run's block structure to a block kind and an identity for grouping.
    private static func classify(_ intent: PresentationIntent?) -> (kind: Block.Kind, identity: Int, listItems: [Int]) {
        guard let intent else { return (.paragraph, -1, []) }
        // Components are ordered innermost-first.
        var listOrdinal: Int?
        var listItems: [Int] = []
        var inList = false
        var tableIndex: Int?
        var rowIndex: Int?
        var columnIndex: Int?
        var heading: Int?
        var isQuote = false
        var isCode = false
        var isBreak = false
        var innermostIdentity = -1
        // Components run from the innermost outwards. A nested item is described by the *first* list item and the *first* list met — the ones it sits in directly; letting the enclosing ones overwrite them gave an inner bullet its parent's number ("2. inner bullet") and inner numbers a bullet.
        var innermostListIsOrdered: Bool?

        for (index, component) in intent.components.enumerated() {
            if index == 0 { innermostIdentity = component.identity }
            switch component.kind {
            case .header(let level): heading = level
            case .listItem(let ordinal):
                if listItems.isEmpty { listOrdinal = ordinal }
                listItems.append(component.identity)
            case .orderedList:
                inList = true
                if innermostListIsOrdered == nil { innermostListIsOrdered = true }
            case .unorderedList:
                inList = true
                if innermostListIsOrdered == nil { innermostListIsOrdered = false }
            case .table: tableIndex = component.identity
            case .tableRow(let row): rowIndex = row
            case .tableCell(let column): columnIndex = column
            case .blockQuote: isQuote = true
            case .codeBlock: isCode = true
            case .thematicBreak: isBreak = true
            case .paragraph: break
            case .tableHeaderRow: rowIndex = headerRowKey
            @unknown default: break
            }
        }

        if let tableIndex, let rowIndex, let columnIndex {
            return (.tableCell(table: tableIndex, row: rowIndex, column: columnIndex), innermostIdentity, [])
        }
        if isBreak { return (.thematicBreak, innermostIdentity, []) }
        if let heading { return (.heading(heading), innermostIdentity, listItems) }
        if inList || listOrdinal != nil {
            // Ordered lists report the ordinal on the list item; unordered lists report ordinal too (1-based position) — distinguish by the kind of the list the item is in.
            return (.listItem(ordinal: innermostListIsOrdered == true ? listOrdinal : nil), innermostIdentity, listItems)
        }
        if isCode { return (.codeBlock, innermostIdentity, []) }
        if isQuote { return (.blockQuote, innermostIdentity, []) }
        return (.paragraph, innermostIdentity, [])
    }
}
