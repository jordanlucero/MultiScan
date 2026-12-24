//
//  PageTextView.swift
//  MultiScan
//
//  The platform text views at the heart of the TextKit 2 text engine.
//
//  Both views are built on an explicit TextKit 2 stack:
//
//      NSTextContentStorage  (storage layer — breaks the attributed string into paragraphs)
//              │
//      NSTextLayoutManager   (layout layer — produces NSTextLayoutFragments)
//              │
//      NSTextContainer       (geometry the viewport lays out into)
//              │
//      PageTextView          (view layer — NSTextView / UITextView subclass)
//
//  The framework text views drive the viewport layout process themselves, which is
//  what makes huge documents cheap to display: only fragments intersecting the
//  viewport are laid out and rendered.
//
//  ⚠️ Never touch `layoutManager` (macOS) on these views — accessing the TextKit 1
//  property makes the view silently fall back to the compatibility text engine.
//
//  ## Inline attachments
//  Artwork captures and tables are `NSTextAttachment`s rendered by registered
//  `NSTextAttachmentViewProvider`s (`AttachmentViewProviders.swift`, `TableAttachmentView.swift`).
//  The text view hosts whatever views the providers return, and keeps those of its tables. The one
//  deliberate limit: arbitrary images, Genmoji and stickers included, aren't a supported attachment
//  kind yet. They'd be silently dropped at save time, so they are refused, and taken out of what is
//  pasted.
//
//  ## Copy, paste, drop
//  Rich text comes in through `PageTextController.preparedForPasting(_:)` on both systems.
//  - iOS asks its paste delegate.
//  - On the Mac `readSelection(from:type:)` is overridden. Left to itself, `NSTextView` prefers RTF,
//    which has no attachments: an illustration cut and pasted a line further down was gone, and the
//    next save deleted its picture.
//  - On the Mac a copied table leaves as a native one (`writeSelection`), which other apps
//    understand. On iOS it leaves as tab-separated text, as it does in an export, from the editor
//    and the Digest alike.
//  - A form only this app reads goes along, and a paste into a page takes that one: it has the tables
//    as they are and the sizes of the headings (`PastedText`). The Mac always writes it. On iOS Copy
//    and Cut put it on the clipboard for text with a table or a heading, and for a drag it goes into
//    the item the system has made (`textDraggableView(_:itemsForDrag:)`).
//
//  ## Editing behavior (2.0 review)
//  - Smart quotes, smart dashes, autocorrection, and spell checking keep the **system defaults**
//    (all on). MultiScan is designed around reading and hand-editing OCR output, whichever engine
//    produced it, so the editor behaves like any other text field on the platform. (Turning the
//    substitutions off was considered and rejected: the user is writing, not transcribing.)
//  - `allowsUndo` on macOS with a per-editor `UndoManager` supplied by the delegate (see
//    `PageTextEditor`), so clearing the typing history on page switch no longer wipes the
//    window's page-reorder undo stack.
//

import SwiftUI

#if os(macOS)
import AppKit

/// TextKit 2 backed NSTextView for page text editing and preview.
final class PageTextView: NSTextView {

    /// The controller this shows the page of. Only the editor has one; the Digest and the export preview don't.
    weak var controller: PageTextController?

    /// The size of the body text in what this shows, when that is no page: whoever sets the text sets it (see `bodySize`).
    var textBodySize: CGFloat?

    /// The views of the tables in the text — see `tableView(for:font:color:)`.
    let tableViews = NSMapTable<NSTextAttachment, TableAttachmentView>.weakToStrongObjects()

    /// Builds a scrollable TextKit 2 text view from an explicitly constructed stack.
    static func makeScrollable(editable: Bool) -> (scrollView: NSScrollView, textView: PageTextView) {
        // Storage → layout → container: the TextKit 2 stack.
        let contentStorage = NSTextContentStorage()
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)

        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.textContainer = container

        let textView = PageTextView(frame: .zero, textContainer: container)
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = true
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.usesFontPanel = false
        textView.importsGraphics = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 10, height: 12)
        textView.drawsBackground = false
        textView.textColor = PageTextStyle.displayColor
        textView.typingAttributes = PageTextStyle.displayAttributes

        // Smart quotes/dashes, text replacement, spelling correction: system defaults (on). Spell-check underlines are useful on OCR output, so make sure they show while editing.
        textView.isContinuousSpellCheckingEnabled = editable

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true

        return (scrollView, textView)
    }

    /// No Genmoji or stickers: the page couldn't keep them (see the file comment).
    override var supportsAdaptiveImageGlyph: Bool { false }

    // MARK: Paste and drop

    /// `type` by its current name. `NSTextView` still reads and writes under the names of long ago (checked on macOS 27.4).
    private static func currentName(of type: NSPasteboard.PasteboardType) -> NSPasteboard.PasteboardType {
        switch type.rawValue {
        case "NeXT RTFD pasteboard type": .rtfd
        case "NeXT Rich Text Format v1.0 pasteboard type": .rtf
        case "Apple HTML pasteboard type": .html
        case "NSStringPboardType": .string
        default: type
        }
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard isEditable, let controller, [.rtfd, .rtf, .html].contains(Self.currentName(of: type)), let pasted = Self.richText(on: pasteboard) else {
            return super.readSelection(from: pasteboard, type: type)
        }
        let text = NSMutableAttributedString(attributedString: controller.preparedForPasting(pasted))
        let range = rangeForUserTextChange
        guard range.location != NSNotFound else { return false }
        if smartInsertDeleteEnabled {
            // The space between two words, when what is pasted brings none.
            var before: NSString?, after: NSString?
            smartInsert(for: text.string, replacing: range, before: &before, after: &after)
            if let before { text.insert(NSAttributedString(string: before as String, attributes: PageTextStyle.displayAttributes), at: 0) }
            if let after { text.append(NSAttributedString(string: after as String, attributes: PageTextStyle.displayAttributes)) }
        }
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: text.string) else { return false }
        contentStorage.replaceCharacters(in: range, with: text)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + text.length, length: 0))
        return true
    }

    /// The best there is: the app's own form, then RTFD, which has the attachments. RTF and HTML don't.
    private static func richText(on pasteboard: NSPasteboard) -> NSAttributedString? {
        if let data = pasteboard.data(forType: .init(PastedText.referencesType)), let text = PastedText.text(fromReferences: data) { return text }
        if let data = pasteboard.data(forType: .rtfd), let text = NSAttributedString(rtfd: data, documentAttributes: nil) { return text }
        if let data = pasteboard.data(forType: .rtf), let text = NSAttributedString(rtf: data, documentAttributes: nil) { return text }
        guard let data = pasteboard.data(forType: .html) else { return nil }
        return try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil)
    }

    // MARK: Copy, cut and drag

    /// What is selected, with each of several selected ranges on lines of its own.
    private var selectedText: NSAttributedString {
        let selected = NSMutableAttributedString()
        for range in selectedRanges {
            if selected.length > 0 { selected.append(NSAttributedString(string: "\n")) }
            selected.append(contentStorage.attributedSubstring(from: range.rangeValue))
        }
        return selected
    }

    /// With the app's own form (see the file comment).
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        let types = super.writablePasteboardTypes
        // None: nothing is selected.
        return types.isEmpty ? types : types + [.init(PastedText.referencesType)]
    }

    override func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        controller?.rememberIllustrations(in: selectedText)
        return super.writeSelection(to: pasteboard, types: types)
    }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let selected = selectedText
        if type.rawValue == PastedText.referencesType {
            return PastedText.references(from: selected, bodySize: bodySize).map { pasteboard.setData($0, forType: type) } ?? false
        }
        let expanded = TextTableRendering.expandingTableAttachments(in: selected, font: PageTextStyle.displayFont)
        // (Handed back as it was: no table in it.)
        guard expanded !== selected else { return super.writeSelection(to: pasteboard, type: type) }

        let range = NSRange(location: 0, length: expanded.length)
        switch Self.currentName(of: type) {
        case .rtfd: return expanded.rtfd(from: range).map { pasteboard.setData($0, forType: type) } ?? false
        case .rtf: return expanded.rtf(from: range).map { pasteboard.setData($0, forType: type) } ?? false
        case .string: return pasteboard.setString(InlineAttachments.searchablePlainText(of: selected), forType: type)
        default: return super.writeSelection(to: pasteboard, type: type)
        }
    }

    // MARK: Into a table with the arrow keys

    override func moveDown(_ sender: Any?) {
        move(to: .first) { super.moveDown(sender) }
    }

    override func moveUp(_ sender: Any?) {
        move(to: .last) { super.moveUp(sender) }
    }

    /// Moves the insertion point, and on into the table when that is what it came to.
    private func move(to entry: TableAttachmentView.Entry, _ step: () -> Void) {
        let before = selectedRange()
        step()
        let now = selectedRange()
        guard isEditable, before.length == 0, now.length == 0, now != before else { return }
        // Beside the table counts, too: in front of it on the way down, behind it on the way up.
        let start = entry == .first ? before.location : before.location - 1
        for index in [start, now.location, now.location - 1] {
            guard let attachment = InlineAttachments.tableAttachment(at: index, in: contentStorage) else { continue }
            scrollRangeToVisible(NSRange(location: index, length: 1))
            textLayoutManager?.textViewportLayoutController.layoutViewport()
            if let table = tableViews.object(forKey: attachment), table.window != nil { table.enter(at: entry) }
            return
        }
    }

    // MARK: Accessibility

    /// The illustrations and tables in view. `NSTextView` leaves its attachment views out, and VoiceOver then has no way to them.
    override func accessibilityChildren() -> [Any]? {
        (super.accessibilityChildren() ?? []) + NSAccessibility.unignoredChildren(from: subviews)
    }

    /// Closes the table cell that is being edited, if one is: what was typed there takes its place in the editor's history.
    func closeTableCell() {
        guard openTableCell != nil else { return }
        window?.makeFirstResponder(self)
    }

    /// The table cell being edited in this text.
    var openTableCell: TableCellField? {
        guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
              let cell = editor.delegate as? TableCellField, cell.isDescendant(of: self) else { return nil }
        return cell
    }
}

extension PageTextView {
    /// Non-optional text storage accessor (NSTextView exposes it as optional).
    /// Despite the name this is the `NSTextStorage` — the attributed string — not the TextKit 2 `NSTextContentStorage` that wraps it.
    var contentStorage: NSTextStorage {
        textStorage ?? NSTextStorage()
    }
}

#else
import UIKit
import UniformTypeIdentifiers

/// TextKit 2 backed UITextView for page text editing and preview.
final class PageTextView: UITextView {

    /// The controller this shows the page of. Only the editor has one; the Digest and the export preview don't.
    weak var controller: PageTextController?

    /// The size of the body text in what this shows, when that is no page: whoever sets the text sets it (see `bodySize`).
    var textBodySize: CGFloat?

    /// The views of the tables in the text — see `tableView(for:font:color:)`.
    let tableViews = NSMapTable<NSTextAttachment, TableAttachmentView>.weakToStrongObjects()

    /// Fired when the preferred content size category (Dynamic Type) changes.
    /// The editing controller re-normalizes its content to the new body size —
    /// attributed strings carry explicit fonts, so they don't rescale on their own.
    var contentSizeCategoryDidChange: (() -> Void)?

    /// Builds a TextKit 2 text view. `UITextView(usingTextLayoutManager: true)`
    /// assembles the same content-storage → layout-manager → container stack that
    /// the macOS side constructs explicitly.
    static func make(editable: Bool) -> PageTextView {
        let textView = PageTextView(usingTextLayoutManager: true)
        textView.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: PageTextView, _: UITraitCollection) in
            view.contentSizeCategoryDidChange?()
        }
        textView.isEditable = editable
        textView.isSelectable = true
        // System-provided formatting controls (edit menu / keyboard) — the app
        // deliberately ships no in-app formatting buttons on iOS.
        textView.allowsEditingTextAttributes = editable
        // Set, not left to the system: asked while the keyboard is up, it says yes for a view like this.
        textView.supportsAdaptiveImageGlyph = false
        // What is pasted or dropped is made into page text (see the `UITextPasteDelegate` conformance below).
        textView.pasteDelegate = textView
        textView.textDragDelegate = textView
        textView.isFindInteractionEnabled = true
        textView.alwaysBounceVertical = true
        textView.keyboardDismissMode = .interactive
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 6, bottom: 12, right: 6)
        textView.font = PageTextStyle.displayFont
        textView.textColor = PageTextStyle.displayColor
        textView.typingAttributes = PageTextStyle.displayAttributes
        // Smart quotes/dashes and autocorrection stay at the system defaults (on) — see the file comment.
        return textView
    }

    override func copy(_ sender: Any?) {
        let selected = contentStorage.attributedSubstring(from: selectedRange)
        controller?.rememberIllustrations(in: selected)
        super.copy(sender)
        if let item = Self.clipboardItem(for: selected, bodySize: bodySize) { UIPasteboard.general.items = [item] }
    }

    override func cut(_ sender: Any?) {
        let selected = contentStorage.attributedSubstring(from: selectedRange)
        controller?.rememberIllustrations(in: selected)
        super.cut(sender)
        if let item = Self.clipboardItem(for: selected, bodySize: bodySize) { UIPasteboard.general.items = [item] }
    }

    /// What goes on the clipboard for text with a table, in place of what `UITextView` puts there: a reference no other app can show, and nothing of the table in the plain text. The same for text with a heading, whose size only the app's own form is sure to keep. Illustrations are left out of what other apps get, being such references. `nil` when there is neither a table nor a heading.
    /// - Parameter bodySize: of the view the text is from (`bodySize`).
    static func clipboardItem(for selected: NSAttributedString, bodySize: CGFloat? = nil) -> [String: Any]? {
        let writtenOut = InlineAttachments.writingOutTables(in: selected)
        guard writtenOut !== selected || bodySize.map({ PastedText.hasOtherSizes(selected, than: $0) }) == true else { return nil }
        let forOthers = NSMutableAttributedString(attributedString: writtenOut)
        for id in InlineAttachments.captureIDs(in: forOthers) { InlineAttachments.removeReference(to: id, from: forOthers) }
        var item = RichText(forOthers).pasteboardItem
        item[PastedText.referencesType] = PastedText.references(from: selected, bodySize: bodySize)
        return item
    }
}

extension PageTextView: UITextDragDelegate {
    /// A dragged table goes to other apps as text, like a copied one — see `clipboardItem(for:)`.
    ///
    /// The system's own item is kept and changed. One made here would need a preview, which the system makes of text only through the old text engine (`UITextDragPreviewRenderer`).
    func textDraggableView(_ textDraggableView: any UIView & UITextDraggable, itemsForDrag dragRequest: any UITextDragRequest) -> [UIDragItem] {
        let items = dragRequest.suggestedItems
        let start = dragRequest.dragRange.start
        let range = NSRange(location: offset(from: beginningOfDocument, to: start), length: offset(from: start, to: dragRequest.dragRange.end))
        if items.count == 1 {
            Self.writeOutTables(of: contentStorage.attributedSubstring(from: range), bodySize: bodySize, in: items[0].itemProvider)
        }
        return items
    }

    /// Has `provider`, which `UITextView` made for `dragged`, hand out the text with its tables written out, in every form it has, and the references for this app beside them. (Registering a type again replaces it. Tried on iOS 27.3.) Without a table, text with a heading only gets the app's own form, and any other is left alone.
    static func writeOutTables(of dragged: NSAttributedString, bodySize: CGFloat? = nil, in provider: NSItemProvider) {
        let writtenOut = InlineAttachments.writingOutTables(in: dragged)
        guard writtenOut !== dragged else {
            if let bodySize, PastedText.hasOtherSizes(dragged, than: bodySize) { registerReferences(from: dragged, bodySize: bodySize, in: provider) }
            return
        }
        // UIKit makes the same forms of this text as it did of the other. (Not marked as `Sendable`, though handing out data on any thread is what a provider is for. Nothing changes this one any more.)
        nonisolated(unsafe) let source = NSItemProvider(object: writtenOut)
        for type in source.registeredTypeIdentifiers where provider.registeredTypeIdentifiers.contains(type) {
            if type == UTType.rtfd.identifier {
                // A package: a folder, which only exists as a file.
                provider.registerFileRepresentation(forTypeIdentifier: type, fileOptions: [], visibility: .all) { done in
                    source.loadFileRepresentation(forTypeIdentifier: type) { url, error in done(url, false, error) }
                }
            } else {
                provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { done in
                    source.loadDataRepresentation(forTypeIdentifier: type) { data, error in done(data, error) }
                }
            }
        }
        registerReferences(from: dragged, bodySize: bodySize, in: provider)
    }

    private static func registerReferences(from dragged: NSAttributedString, bodySize: CGFloat?, in provider: NSItemProvider) {
        let references = PastedText.references(from: dragged, bodySize: bodySize)
        provider.registerDataRepresentation(forTypeIdentifier: PastedText.referencesType, visibility: .all) { done in
            done(references, nil)
            return nil
        }
    }
}

extension PageTextView: UITextPasteDelegate {
    /// The app's own form, when the clipboard has it — see `clipboardItem(for:)`.
    func textPasteConfigurationSupporting(_ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting, transform item: any UITextPasteItem) {
        guard item.itemProvider.hasItemConformingToTypeIdentifier(PastedText.referencesType) else { return item.setDefaultResult() }
        _ = item.itemProvider.loadDataRepresentation(forTypeIdentifier: PastedText.referencesType) { data, _ in
            Task { @MainActor in
                if let text = data.flatMap(PastedText.text(fromReferences:)) {
                    item.setResult(attributedString: text)
                } else {
                    item.setDefaultResult()
                }
            }
        }
    }

    /// What a paste or a drop puts into the text — see `PastedText`.
    func textPasteConfigurationSupporting(
        _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
        combineItemAttributedStrings itemStrings: [NSAttributedString],
        for textRange: UITextRange
    ) -> NSAttributedString {
        let combined = NSMutableAttributedString()
        for string in itemStrings { combined.append(string) }
        return controller?.preparedForPasting(combined) ?? PastedText.prepared(combined)
    }
}

extension PageTextView {
    /// Shared name with the macOS accessor so the controller code is platform-neutral.
    var contentStorage: NSTextStorage {
        textStorage
    }
}
#endif

// MARK: - The text's size

private extension PageTextView {
    /// The size of the body text, for `PastedText.references(from:bodySize:)`. A page has the display font's; the Digest and the export preview have sizes of their own.
    var bodySize: CGFloat? {
        controller == nil ? textBodySize : PageTextStyle.displayFont.pointSize
    }
}

// MARK: - Attachments in the text

extension PageTextView {
    /// The text view an attachment's view is in.
    static func containing(_ view: PlatformView) -> PageTextView? {
        var ancestor: PlatformView? = view
        while let view = ancestor {
            if let textView = view as? PageTextView { return textView }
            ancestor = view.superview
        }
        return nil
    }

    /// Where `attachment` is in the text.
    func range(of attachment: NSTextAttachment) -> NSRange? {
        var found: NSRange?
        InlineAttachments.enumerateAttachments(in: contentStorage) { candidate, range in
            if candidate === attachment { found = range }
        }
        return found
    }

    /// Has the lines of `range` laid out again, for an attachment whose size changed.
    func invalidateLayout(of range: NSRange) {
        guard let textLayoutManager, let contentManager = textLayoutManager.textContentManager,
              let start = contentManager.location(contentManager.documentRange.location, offsetBy: range.location),
              let end = contentManager.location(start, offsetBy: range.length),
              let textRange = NSTextRange(location: start, end: end) else { return }
        textLayoutManager.invalidateLayout(for: textRange)
    }

    func invalidateLayout(of attachment: NSTextAttachment) {
        range(of: attachment).map(invalidateLayout)
    }
}
