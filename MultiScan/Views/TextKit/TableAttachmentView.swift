//
//  TableAttachmentView.swift
//  MultiScan
//
//  An inline table in a page's text: a grid with the cells' text, in the font and color of the text around it. On the Mac, in the editor, the cells are edited here. On iOS, and in views that only show text (the Digest, the export preview), it is for reading.
//
//  Where everything goes is worked out by `TableLayout`. A table wider than the line scrolls sideways.
//
//  ## Editing (macOS)
//  Every cell is a text field. What is typed goes into the attachment at once (`InlineAttachments.setTable`), and the page is saved the way it is after typing in the text, so nothing is lost when the page is left with a cell still open.
//  - **Undo.** While a cell is open it has a history of its own for the typing in it. Closed, it is one step in the editor's history (`PageTextController.cellWasEdited`). Undo in a cell with nothing left to take back goes on in the editor's history (`CellUndoManager`). One manager for both was tried and crashes: the cells share the window's field editor, and its typing steps refer to text that has moved on to the next cell.
//  - **Keyboard.** The arrow keys go into a table from the text above and below it (`PageTextView.moveDown`). In it, Tab and Shift-Tab go from cell to cell, Return and the up and down arrows from row to row, and Escape back to the text. Option-Return is a line break.
//  - **The insertion point of the text** is put behind the table while a cell is open, so what is inserted then (an illustration) goes after the table.
//
//  ## The view outlives its place in the layout
//  TextKit asks for a new attachment view whenever the text around it changes, with every keystroke on the page. `PageTextView.tableView(for:…)` hands out the one there is, instead of measuring and building the whole table again.
//

import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Provider

/// `nonisolated` like its base class; see the note at the capture provider.
nonisolated final class TableAttachmentViewProvider: NSTextAttachmentViewProvider {
    private weak var parentView: PlatformView?

    override init(textAttachment: NSTextAttachment, parentView: PlatformView?, textLayoutManager: NSTextLayoutManager?, location: any NSTextLocation) {
        self.parentView = parentView
        super.init(textAttachment: textAttachment, parentView: parentView, textLayoutManager: textLayoutManager, location: location)
        tracksTextAttachmentViewBounds = true
    }

    override func loadView() {
        nonisolated(unsafe) let provider = self
        MainActor.assumeIsolated {
            provider.view = provider.tableView
        }
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation, textContainer: NSTextContainer?, proposedLineFragment: CGRect, position: CGPoint) -> CGRect {
        nonisolated(unsafe) let provider = self
        // The whole line, however narrow the table: text on the same line would stand beside its last row.
        let width = max(proposedLineFragment.width, 40)
        let height = MainActor.assumeIsolated { provider.tableView?.height(forWidth: width) ?? 0 }
        return CGRect(x: 0, y: 0, width: width, height: height)
    }

    @MainActor private var tableView: TableAttachmentView? {
        guard let textAttachment else { return nil }
        let attributes = attributesInText
        let font = attributes[.font] as? PlatformFont ?? PageTextStyle.displayFont
        let color = attributes[.foregroundColor] as? PlatformColor ?? PageTextStyle.displayColor
        if let textView = parentView.flatMap(PageTextView.containing) {
            return textView.tableView(for: textAttachment, font: font, color: color)
        }
        return (view as? TableAttachmentView) ?? TableAttachmentView(attachment: textAttachment, font: font, color: color)
    }

    /// How the attachment is set. (`attachmentBounds` is told; `loadView` isn't.)
    private var attributesInText: [NSAttributedString.Key: Any] {
        guard let storage = textLayoutManager?.textContentManager as? NSTextContentStorage, let text = storage.textStorage else { return [:] }
        let index = storage.offset(from: storage.documentRange.location, to: location)
        return index >= 0 && index < text.length ? text.attributes(at: index, effectiveRange: nil) : [:]
    }
}

// MARK: - Both systems

extension PageTextView {
    /// The view of a table in this text: the one there is, or a new one when there is none yet or the text is set differently now.
    func tableView(for attachment: NSTextAttachment, font: PlatformFont, color: PlatformColor) -> TableAttachmentView {
        if let existing = tableViews.object(forKey: attachment), existing.font == font, existing.color == color { return existing }
        let view = TableAttachmentView(attachment: attachment, font: font, color: color)
        tableViews.setObject(view, forKey: attachment)
        return view
    }
}

private extension TextTableModel {
    init(of attachment: NSTextAttachment?) {
        if let attachment, case .table(let table) = InlineAttachments.kind(of: attachment) {
            self = table
        } else {
            self.init(rows: [])
        }
    }

    var summary: String {
        String(localized: "Table with \(rowCount) rows and \(columnCount) columns", comment: "Accessibility label for an inline table")
    }
}

extension TextTableModel {
    /// The whole table as VoiceOver says it where it can't go into the cells (`PageTextView.setSpokenName(of:)`). A row is a line, with commas between its cells so that they don't run into each other.
    var spokenText: String {
        ([summary] + rows.map { $0.filter { !$0.isEmpty }.joined(separator: ", ") }).joined(separator: "\n")
    }
}

/// How strong the lines of a table are in the color of its text. The width is the same with Increase Contrast, because the layout is measured with it.
private func tableLineOpacity(increasesContrast: Bool) -> CGFloat {
    increasesContrast ? 0.6 : 0.25
}

#if os(macOS)

// MARK: - macOS

final class TableAttachmentView: NSView {
    let font: NSFont
    let color: NSColor
    private(set) weak var attachment: NSTextAttachment?
    private var table: TextTableModel
    private var measured: (width: CGFloat, layout: TableLayout)?

    private let scrollView = TableScrollView()
    private let grid: TableGridView
    /// In reading order, a row at a time.
    private let cells: [TableCellField]

    /// The cell being edited, and what it said before.
    private var edited: (cell: TableCellField, original: String)?
    private lazy var cellUndoManager = CellUndoManager(table: self)

    init(attachment: NSTextAttachment, font: NSFont, color: NSColor) {
        let table = TextTableModel(of: attachment)
        self.attachment = attachment
        self.table = table
        self.font = font
        self.color = color
        grid = TableGridView(color: color)
        cells = table.rows.enumerated().flatMap { row, texts in
            texts.enumerated().map { column, text in
                let cell = TableCellField(wrappingLabelWithString: text)
                cell.row = row
                cell.column = column
                cell.font = TableLayout.font(forRow: row, of: table, base: font)
                cell.textColor = color
                return cell
            }
        }
        super.init(frame: .zero)

        for cell in cells {
            cell.delegate = self
            grid.addSubview(cell)
        }
        scrollView.documentView = grid
        addSubview(scrollView)

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(table.summary)
        setAccessibilityChildren(NSAccessibility.unignoredChildren(from: cells))
        labelCells()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    private var textView: PageTextView? { PageTextView.containing(self) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let isEditable = textView?.isEditable ?? false
        for cell in cells {
            cell.isEditable = isEditable
            cell.isSelectable = isEditable
        }
    }

    // MARK: Layout

    func height(forWidth width: CGFloat) -> CGFloat {
        tableLayout(forWidth: width).size.height + InlineAttachmentViewProviders.verticalPadding
    }

    private func tableLayout(forWidth width: CGFloat) -> TableLayout {
        if let measured, measured.width == width { return measured.layout }
        let new = TableLayout(table, font: font, availableWidth: width)
        measured = (width, new)
        return new
    }

    override func layout() {
        super.layout()
        let layout = tableLayout(forWidth: bounds.width)
        scrollView.frame = bounds.insetBy(dx: 0, dy: InlineAttachmentViewProviders.verticalPadding / 2)
        grid.setFrameSize(layout.size)
        grid.lines = layout.lines
        for cell in cells {
            cell.frame = layout.textFrame(row: cell.row, column: cell.column).insetBy(dx: -TableLayout.fieldMargin, dy: 0)
        }
    }

    /// After a cell's text changed: the columns and rows fit it again, and the text below moves when the table has another height.
    private func contentDidChange() {
        measured = nil
        needsLayout = true
        let height = height(forWidth: bounds.width)
        guard bounds.width > 0, abs(height - bounds.height) > 0.5 else { return }
        // It takes both, as for an illustration (`PageTextController.captureDidChange`).
        setFrameSize(NSSize(width: bounds.width, height: height))
        if let attachment { textView?.invalidateLayout(of: attachment) }
    }

    /// Shows what the attachment says now (a change to a cell was undone).
    func reload() {
        table = TextTableModel(of: attachment)
        for cell in cells {
            let text = table.rows[cell.row][cell.column]
            if cell.stringValue != text { cell.stringValue = text }
        }
        labelCells()
        contentDidChange()
    }

    /// "Row 3, Price": what VoiceOver says a cell is, besides its text.
    private func labelCells() {
        for cell in cells {
            let header = table.hasHeaderRow ? table.rows[0][cell.column] : ""
            cell.setAccessibilityLabel(
                header.isEmpty || cell.row == 0
                    ? String(localized: "Row \(cell.row + 1), column \(cell.column + 1)", comment: "Accessibility label for a cell of an inline table")
                    : String(localized: "Row \(cell.row + 1), \(header)", comment: "Accessibility label for a cell of an inline table; the second value is the column's heading")
            )
        }
    }

    // MARK: Going from cell to cell

    enum Entry { case first, last }

    /// Opens a cell of the first or last row, for someone coming from the text above or below.
    func enter(at entry: Entry) {
        guard let cell = entry == .first ? cells.first : cells.last(where: { $0.column == 0 }) else { return }
        open(cell)
    }

    /// Opens the cell with its text selected, or goes back to the text when there is no such cell.
    private func open(_ cell: TableCellField?, orLeaveBehindTable isBehind: Bool = true) {
        guard let cell else { return leave(behindTable: isBehind) }
        window?.makeFirstResponder(cell)
        // Sideways in the table, then up and down in the page.
        cell.scrollToVisible(cell.bounds)
        if let textView { textView.scrollToVisible(cell.convert(cell.bounds, to: textView)) }
    }

    /// Back to the text, with the insertion point next to the table.
    fileprivate func leave(behindTable isBehind: Bool = true) {
        guard let textView, let attachment, let range = textView.range(of: attachment) else { return }
        window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: isBehind ? range.upperBound : range.location, length: 0))
    }

    private func cell(row: Int, column: Int) -> TableCellField? {
        cells.first { $0.row == row && $0.column == column }
    }

    // MARK: Editing

    fileprivate func cellDidOpen(_ cell: TableCellField) {
        edited = (cell, cell.stringValue)
        guard let textView, let attachment, let range = textView.range(of: attachment) else { return }
        textView.setSelectedRange(NSRange(location: range.upperBound, length: 0))
    }

    /// The insertion point moved in the open cell.
    fileprivate func cellSelectionDidChange() {
        textView?.controller?.selectionDidChange()
    }

    fileprivate var undoManagerForCells: UndoManager { cellUndoManager }
    fileprivate var editorUndoManager: UndoManager? { textView?.controller?.editorUndoManager }

    /// The open cell's text and where the insertion point is in it, for `PageTextController.readingPosition()`: the whole table's text, a cell a line, and the place in that.
    var readingPlace: (text: String, selection: NSRange)? {
        guard let edited, let editor = edited.cell.currentEditor() else { return nil }
        let texts = cells.map(\.stringValue)
        guard let index = cells.firstIndex(of: edited.cell) else { return nil }
        let start = texts[..<index].reduce(0) { $0 + ($1 as NSString).length + 1 }
        return (texts.joined(separator: "\n"), NSRange(location: start + editor.selectedRange.location, length: editor.selectedRange.length))
    }
}

extension TableAttachmentView: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        openCellDidChange()
    }

    fileprivate func openCellDidChange() {
        guard let cell = edited?.cell, let attachment else { return }
        table.rows[cell.row][cell.column] = cell.stringValue
        InlineAttachments.setTable(table, of: attachment)
        contentDidChange()
        textView?.controller?.cellTextDidChange()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let edited, notification.object as? TableCellField === edited.cell else { return }
        self.edited = nil
        cellUndoManager.removeAllActions()
        labelCells()
        guard let attachment, edited.cell.stringValue != edited.original else { return }
        textView?.controller?.cellWasEdited(row: edited.cell.row, column: edited.cell.column, of: attachment, from: edited.original)
    }

    func control(_ control: NSControl, textView editor: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let cell = control as? TableCellField, let index = cells.firstIndex(of: cell) else { return false }
        /// Whether the insertion point is on the same line as `location`.
        func isOnLine(of location: Int) -> Bool {
            editor.firstRect(forCharacterRange: NSRange(location: editor.selectedRange().location, length: 0), actualRange: nil).minY
                == editor.firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil).minY
        }
        switch selector {
        case #selector(NSResponder.insertTab(_:)):
            open(index + 1 < cells.count ? cells[index + 1] : nil)
        case #selector(NSResponder.insertBacktab(_:)):
            open(index > 0 ? cells[index - 1] : nil, orLeaveBehindTable: false)
        case #selector(NSResponder.insertNewline(_:)):
            open(self.cell(row: cell.row + 1, column: cell.column))
        case #selector(NSResponder.moveDown(_:)) where isOnLine(of: (editor.string as NSString).length):
            open(self.cell(row: cell.row + 1, column: cell.column))
        case #selector(NSResponder.moveUp(_:)) where isOnLine(of: 0):
            open(self.cell(row: cell.row - 1, column: cell.column), orLeaveBehindTable: false)
        case #selector(NSResponder.cancelOperation(_:)):
            leave()
        default:
            return false
        }
        return true
    }
}

/// One cell. Its field editor asks it, as its delegate, for the undo manager, and tells it when the insertion point moves.
final class TableCellField: NSTextField, NSTextViewDelegate {
    fileprivate(set) var row = 0
    fileprivate(set) var column = 0

    var table: TableAttachmentView? { delegate as? TableAttachmentView }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        table?.cellDidOpen(self)
        return true
    }

    func undoManager(for editor: NSTextView) -> UndoManager? {
        table?.undoManagerForCells
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        table?.cellSelectionDidChange()
    }
}

/// The history of the typing in the open cell, and the editor's behind it: with nothing left to take back in the cell, undo closes it and goes on in the text.
private final class CellUndoManager: UndoManager {
    private weak var table: TableAttachmentView?

    init(table: TableAttachmentView) {
        self.table = table
        super.init()
    }

    override var canUndo: Bool { super.canUndo || table?.editorUndoManager?.canUndo == true }
    override var canRedo: Bool { super.canRedo || table?.editorUndoManager?.canRedo == true }
    override var undoActionName: String { super.canUndo ? super.undoActionName : table?.editorUndoManager?.undoActionName ?? "" }
    override var redoActionName: String { super.canRedo ? super.redoActionName : table?.editorUndoManager?.redoActionName ?? "" }
    override var undoMenuItemTitle: String { undoMenuTitle(forUndoActionName: undoActionName) }
    override var redoMenuItemTitle: String { redoMenuTitle(forUndoActionName: redoActionName) }

    override func undo() {
        if super.canUndo {
            super.undo()
            // The field doesn't say so (see `PageTextController.historyDidStep`).
            table?.openCellDidChange()
            return
        }
        let editor = table?.editorUndoManager
        table?.leave()
        editor?.undo()
    }

    override func redo() {
        if super.canRedo {
            super.redo()
            table?.openCellDidChange()
            return
        }
        let editor = table?.editorUndoManager
        table?.leave()
        editor?.redo()
    }
}

/// Holds the cells and draws the lines between them.
private final class TableGridView: NSView {
    private let color: NSColor
    var lines: [CGRect] = [] {
        didSet { if lines != oldValue { needsDisplay = true } }
    }

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// Increase Contrast was turned on or off, which changes the appearance.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        color.withAlphaComponent(tableLineOpacity(increasesContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)).setFill()
        for line in lines { line.fill(using: .sourceOver) }
    }
}

/// Scrolls sideways only. Everything else is the page's to scroll.
private final class TableScrollView: NSScrollView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasHorizontalScroller = true
        autohidesScrollers = true
        // The other kind takes its height from the last row.
        scrollerStyle = .overlay
        verticalScrollElasticity = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func scrollWheel(with event: NSEvent) {
        let isWider = (documentView?.frame.width ?? 0) > contentSize.width
        if isWider, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

#else

// MARK: - iOS

/// Read-only: UIKit has no text tables, and tables are edited on the Mac.
final class TableAttachmentView: UIView {
    let font: UIFont
    let color: UIColor
    private let table: TextTableModel
    private var measured: (width: CGFloat, layout: TableLayout)?

    private let scrollView = UIScrollView()
    private let grid: TableGridView
    /// In reading order, a row at a time.
    private let cells: [TableCellLabel]

    init(attachment: NSTextAttachment, font: UIFont, color: UIColor) {
        let table = TextTableModel(of: attachment)
        self.table = table
        self.font = font
        self.color = color
        grid = TableGridView(color: color)
        cells = table.rows.enumerated().flatMap { row, texts in
            texts.enumerated().map { column, text in
                let cell = TableCellLabel(row: row, column: column)
                cell.text = text
                cell.font = TableLayout.font(forRow: row, of: table, base: font)
                cell.textColor = color
                return cell
            }
        }
        super.init(frame: .zero)

        cells.forEach(grid.addSubview)
        scrollView.addSubview(grid)
        addSubview(scrollView)

        // VoiceOver reads a cell with its column's heading, and says where in the table it is.
        accessibilityContainerType = .dataTable
        accessibilityLabel = table.summary
        accessibilityElements = cells
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func height(forWidth width: CGFloat) -> CGFloat {
        tableLayout(forWidth: width).size.height + InlineAttachmentViewProviders.verticalPadding
    }

    private func tableLayout(forWidth width: CGFloat) -> TableLayout {
        if let measured, measured.width == width { return measured.layout }
        let new = TableLayout(table, font: font, availableWidth: width)
        measured = (width, new)
        return new
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = tableLayout(forWidth: bounds.width)
        scrollView.frame = bounds.insetBy(dx: 0, dy: InlineAttachmentViewProviders.verticalPadding / 2)
        scrollView.contentSize = layout.size
        // Nothing to scroll: a touch is the text's.
        scrollView.isUserInteractionEnabled = layout.size.width > bounds.width
        grid.frame = CGRect(origin: .zero, size: layout.size)
        grid.lines = layout.lines
        for cell in cells {
            // A label centers its text; in a table it begins at the top of the row.
            var frame = layout.textFrame(row: cell.row, column: cell.column)
            frame.size.height = min(cell.sizeThatFits(frame.size).height, frame.height)
            cell.frame = frame
        }
    }
}

extension TableAttachmentView: UIAccessibilityContainerDataTable {
    func accessibilityDataTableCellElement(forRow row: Int, column: Int) -> (any UIAccessibilityContainerDataTableCell)? {
        cells.first { $0.row == row && $0.column == column }
    }

    func accessibilityRowCount() -> Int { table.rowCount }
    func accessibilityColumnCount() -> Int { table.columnCount }

    func accessibilityHeaderElements(forColumn column: Int) -> [any UIAccessibilityContainerDataTableCell]? {
        table.hasHeaderRow ? cells.first { $0.row == 0 && $0.column == column }.map { [$0] } : nil
    }
}

private final class TableCellLabel: UILabel, UIAccessibilityContainerDataTableCell {
    let row: Int
    let column: Int

    init(row: Int, column: Int) {
        self.row = row
        self.column = column
        super.init(frame: .zero)
        numberOfLines = 0
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func accessibilityRowRange() -> NSRange { NSRange(location: row, length: 1) }
    func accessibilityColumnRange() -> NSRange { NSRange(location: column, length: 1) }
}

/// Holds the cells and draws the lines between them.
private final class TableGridView: UIView {
    private let color: UIColor
    var lines: [CGRect] = [] {
        didSet { if lines != oldValue { setNeedsDisplay() } }
    }

    init(color: UIColor) {
        self.color = color
        super.init(frame: .zero)
        isOpaque = false
        registerForTraitChanges([UITraitAccessibilityContrast.self]) { (view: TableGridView, _: UITraitCollection) in
            view.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ rect: CGRect) {
        color.withAlphaComponent(tableLineOpacity(increasesContrast: traitCollection.accessibilityContrast == .high)).setFill()
        for line in lines { UIRectFillUsingBlendMode(line, .normal) }
    }
}

#endif
