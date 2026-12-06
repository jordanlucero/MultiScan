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
//  `NSTextAttachmentViewProvider`s (`AttachmentViewProviders.swift`). Nothing here is
//  attachment-specific: the text view hosts whatever views the providers return. The one
//  deliberate limit is `importsGraphics = false` / no image paste on iOS — arbitrary pasted
//  images aren't a supported attachment kind yet, so they'd be silently dropped at save time.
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
        textView.textColor = .labelColor
        textView.typingAttributes = [
            .font: PageTextStyle.displayFont,
            .foregroundColor: NSColor.labelColor
        ]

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

/// TextKit 2 backed UITextView for page text editing and preview.
final class PageTextView: UITextView {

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
        // Pasted and dropped content loses its pictures and files (see the `UITextPasteDelegate` conformance below).
        textView.pasteDelegate = textView
        textView.isFindInteractionEnabled = true
        textView.alwaysBounceVertical = true
        textView.keyboardDismissMode = .interactive
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 6, bottom: 12, right: 6)
        textView.font = PageTextStyle.displayFont
        textView.textColor = .label
        textView.typingAttributes = [
            .font: PageTextStyle.displayFont,
            .foregroundColor: UIColor.label
        ]
        // Smart quotes/dashes and autocorrection stay at the system defaults (on) — see the file comment.
        return textView
    }
}

extension PageTextView: UITextPasteDelegate {
    /// What a paste or a drop puts into the text: the pasted strings as they are, minus every attachment that isn't one of MultiScan's own references.
    ///
    /// A pasted photo is not a supported attachment — the Mac editor refuses them (`importsGraphics = false`) — and nothing downstream drops one: its full bytes would be stored inside the page's text and again in the project's export cache, re-encoded on every save. A folder or package attachment is worse (see `InlineAttachments.kind(of:)`). MultiScan's capture and table references are kept, so an illustration can be moved by cut and paste.
    func textPasteConfigurationSupporting(
        _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
        combineItemAttributedStrings itemStrings: [NSAttributedString],
        for textRange: UITextRange
    ) -> NSAttributedString {
        let combined = NSMutableAttributedString()
        for string in itemStrings { combined.append(string) }

        var foreign: [NSRange] = []
        InlineAttachments.enumerateAttachments(in: combined) { attachment, range in
            switch InlineAttachments.kind(of: attachment) {
            case .capture, .table: break
            case .image, .unknown: foreign.append(range)
            }
        }
        for range in foreign.reversed() {
            combined.deleteCharacters(in: range)
        }
        return combined
    }
}

extension PageTextView {
    /// Shared name with the macOS accessor so the controller code is platform-neutral.
    var contentStorage: NSTextStorage {
        textStorage
    }
}
#endif
