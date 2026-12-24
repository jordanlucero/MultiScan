//
//  TableLayout.swift
//  MultiScan
//
//  Where the cells of an inline table go: how wide each column is, how tall each row.
//
//  The attachment's view (`TableAttachmentView`) and the room TextKit makes for it (`TableAttachmentViewProvider.attachmentBounds`) both ask here, so that they always agree. No views are involved: TextKit asks during layout, before there is one.
//
//  Columns get the width of their text while that fits. When it doesn't, the wide ones give way and their cells wrap, down to the longest word (a number is never broken in two). A table that is too wide even so keeps readable columns and becomes wider than the line; the view then scrolls sideways.
//

import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct TableLayout {
    /// The space between a cell's edge and its text.
    static let cellPadding = CGSize(width: 6, height: 3)
    /// The line between two cells, and around the table.
    static let lineWidth: CGFloat = 1

    /// Each column's text width, without padding and lines.
    let columnWidths: [CGFloat]
    /// Each row's text height, without padding and lines.
    let rowHeights: [CGFloat]

    /// - Parameters:
    ///   - font: what the cells are set in (header cells in bold).
    ///   - availableWidth: the width of the line the table is on.
    init(_ table: TextTableModel, font: PlatformFont, availableWidth: CGFloat) {
        let columns = table.columnCount
        guard columns > 0 else {
            columnWidths = []
            rowHeights = []
            return
        }
        let boldFont = Self.font(forRow: 0, of: table, base: font)
        func cellFont(_ row: Int) -> PlatformFont { table.hasHeaderRow && row == 0 ? boldFont : font }

        // What each column would take on one line, and what it can't do without.
        var natural = Array(repeating: font.pointSize, count: columns)
        var minimum = natural
        for (row, cells) in table.rows.enumerated() {
            for (column, text) in cells.enumerated() where !text.isEmpty {
                natural[column] = max(natural[column], Self.size(of: text, font: cellFont(row)).width)
                let longestWord = text.split(whereSeparator: \.isWhitespace).max { $0.count < $1.count } ?? ""
                minimum[column] = max(minimum[column], Self.size(of: String(longestWord), font: cellFont(row)).width)
            }
        }
        minimum = zip(minimum, natural).map { min($0, $1, font.pointSize * 14) }

        let space = availableWidth - CGFloat(columns) * (2 * Self.cellPadding.width + Self.lineWidth) - Self.lineWidth
        let naturalSum = natural.reduce(0, +), minimumSum = minimum.reduce(0, +)
        let widths: [CGFloat]
        if naturalSum <= space {
            widths = natural
        } else if minimumSum <= space {
            let share = (space - minimumSum) / (naturalSum - minimumSum)
            widths = zip(minimum, natural).map { ($0 + ($1 - $0) * share).rounded(.down) }
        } else {
            // It has to scroll anyway: no need for columns one word wide.
            widths = zip(minimum, natural).map { max($0, min($1, font.pointSize * 14)) }
        }

        columnWidths = widths
        rowHeights = table.rows.enumerated().map { row, cells in
            let font = cellFont(row)
            return zip(cells, widths).reduce(Self.size(of: " ", font: font).height) { height, cell in
                cell.0.isEmpty ? height : max(height, Self.size(of: cell.0, font: font, width: cell.1).height)
            }
        }
    }

    /// The whole table, lines included.
    var size: CGSize {
        guard !columnWidths.isEmpty else { return .zero }
        return CGSize(
            width: columnWidths.reduce(Self.lineWidth) { $0 + $1 + 2 * Self.cellPadding.width + Self.lineWidth },
            height: rowHeights.reduce(Self.lineWidth) { $0 + $1 + 2 * Self.cellPadding.height + Self.lineWidth }
        )
    }

    /// Where a cell's text goes, from the table's upper left corner.
    func textFrame(row: Int, column: Int) -> CGRect {
        CGRect(
            x: columnWidths[..<column].reduce(Self.lineWidth + Self.cellPadding.width) { $0 + $1 + 2 * Self.cellPadding.width + Self.lineWidth },
            y: rowHeights[..<row].reduce(Self.lineWidth + Self.cellPadding.height) { $0 + $1 + 2 * Self.cellPadding.height + Self.lineWidth },
            width: columnWidths[column],
            height: rowHeights[row]
        )
    }

    /// The lines around and between the cells.
    var lines: [CGRect] {
        guard !columnWidths.isEmpty else { return [] }
        let size = size
        var x: CGFloat = 0, y: CGFloat = 0
        var lines = [CGRect(x: 0, y: 0, width: Self.lineWidth, height: size.height), CGRect(x: 0, y: 0, width: size.width, height: Self.lineWidth)]
        for width in columnWidths {
            x += width + 2 * Self.cellPadding.width + Self.lineWidth
            lines.append(CGRect(x: x, y: 0, width: Self.lineWidth, height: size.height))
        }
        for height in rowHeights {
            y += height + 2 * Self.cellPadding.height + Self.lineWidth
            lines.append(CGRect(x: 0, y: y, width: size.width, height: Self.lineWidth))
        }
        return lines
    }

    /// Header cells are bold; the others are set as the text around the table is, without its traits.
    static func font(forRow row: Int, of table: TextTableModel, base: PlatformFont) -> PlatformFont {
        base.applyingTraits(bold: table.hasHeaderRow && row == 0, italic: false)
    }

    /// How much room `text` takes, on one line or wrapped to `width`.
    private static func size(of text: String, font: PlatformFont, width: CGFloat = 100_000) -> CGSize {
        #if os(macOS)
        // Asked of a text field, which is what draws it: its lines are a little higher than the string's own measurement in some fonts, and a last line that doesn't fit isn't drawn at all.
        ruler.stringValue = text
        ruler.font = font
        let size = ruler.cellSize(forBounds: CGRect(x: 0, y: 0, width: width + 2 * fieldMargin, height: 100_000))
        return CGSize(width: size.width.rounded(.up) - 2 * fieldMargin, height: size.height.rounded(.up))
        #else
        // Rounded up, with a point to spare: a label given exactly the width of its text can still decide to wrap it.
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        )
        return CGSize(width: bounds.width.rounded(.up) + 1, height: bounds.height.rounded(.up))
        #endif
    }

    #if os(macOS)
    /// What a text field keeps free on each side of its text.
    static let fieldMargin: CGFloat = 2
    private static let ruler = NSTextField(wrappingLabelWithString: "").cell!
    #endif
}
