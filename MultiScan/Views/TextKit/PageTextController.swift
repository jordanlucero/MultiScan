//
//  PageTextController.swift
//  MultiScan
//
//  The editing controller between a Page model and the TextKit 2 text view.
//
//  One controller exists per selected page (created on page switch, like the old EditablePageText). It owns the authoritative text snapshot, debounces auto-save, routes formatting and Smart Cleanup edits into the text view's storage with undo support on both platforms, normalizes fonts at the storage boundary, and manages the page's inline artwork captures.
//
//  ## Ownership & Lifecycle
//  - `init` decodes the page's persisted text once (RTF or RTFD), normalizes it to the display font, and registers the page's captures with `CaptureImageStore` so their attachment views can draw.
//  - `attach(_:)` loads the snapshot into a platform text view (called by PageTextEditor).
//  - `textDidChange()` (from the view delegate) refreshes statistics and schedules a debounced save. While a view is attached, **the view's storage is the authoritative text** (`currentText` reads it); the stored snapshot is only refreshed when the view detaches, so a keystroke no longer copies the whole page.
//  - `detach()` performs a final save and severs the view link, so a debounce that fires after a page switch can never read another page's storage.
//
//  ## Undo
//  Typing undo is native to NSTextView/UITextView. On macOS the text view uses this controller's `editorUndoManager` (handed over by `PageTextEditor`'s delegate), so clearing it on page load leaves the window's page-reorder history intact. Programmatic edits (formatting, Remove Line Breaks, Smart Cleanup, inserting/removing captures) register snapshot-based undo actions on the same manager, so they participate in the same stack on both platforms.
//
//  ## Tables (macOS)
//  On the Mac, table reference attachments are expanded into `NSTextTable` paragraphs when the page loads (`TextTableRendering.expandingTableAttachments`) and collapsed back on save, so the stored page is the same cross-platform attachment form. iOS shows the attachment view read-only.
//
//  ## Where the editor is (the Line Guide)
//  `readingPosition()` says where the insertion point is — or the two ends of the selection — with the text around it, and `onReadingPositionChanged` says when that has changed (the selection moved, or the text was edited). `LineGuideSession` finds the place on the page from that. Nothing is worked out unless it is asked for.
//
//  ## Captures
//  `insertCapture(_:)` places a reference attachment on its own paragraph at the caret; `removeCapture(_:)` deletes the attachment *and* the model; `toggleDraft(forCapture:)` flips the flag and refreshes the attachment view. The controller is the `CaptureImageStore.actionHandler` while attached, so the attachment views' menus reach it.
//

import SwiftUI
import SwiftData
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@Observable
final class PageTextController {

    // MARK: - State

    @ObservationIgnored let page: Page
    @ObservationIgnored private(set) weak var textView: PageTextView?

    /// Snapshot of the editor content (display-font normalized) used while **no view is attached**: programmatic edits from the iPhone's overflow menu, Smart Cleanup on iPhone, and the final save after detach all read and write it. While a view is attached, `currentText` reads the view's storage instead.
    ///
    /// **It must never be older than what has been saved.** A text view can go away without the page changing — the text panel is hidden, the iPhone's text sheet steps aside for the page grid or a dialog — and the next view to attach is loaded from here. `saveNow()` therefore refreshes it, and `editorViewWillGoAway(_:)` takes the view's last content. (It used to be refreshed only by `detach()`: a view that came back showed the page as it was when it was opened, and the next keystroke saved that over everything typed since.)
    @ObservationIgnored private(set) var snapshot: NSAttributedString

    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private(set) var hasUnsavedChanges = false

    /// The body size the content is normalized to right now. Fonts go back to the storage font *relative to this* — on iOS the display font follows Dynamic Type and can change while a page is open, so the size has to be the one the text was actually given, not whatever the display font is at save time (see `RichTextArchiver.normalizedForStorage`).
    @ObservationIgnored private var displayBaseSize: CGFloat

    /// macOS: the editor's own undo manager (see the file comment). Unused on iOS, where the text view provides one.
    @ObservationIgnored let editorUndoManager = UndoManager()

    /// What this editor's history begins with, when its page's text was put there wholesale just now — read again, or restored to Apple Vision's — instead of typed: undoing past the first edit made here undoes that. `ReviewView` sets it on the controller it builds after such a replacement; `attach` puts it at the bottom of the history it has just cleared.
    ///
    /// The replacement itself is an action of the window's undo manager (`NavigationState.registerTextReplacement`), since it can happen to any page. But undo goes to *this* editor while it has focus (the Mac's `editorUndoManager`, the text view's own on iOS), and a ⌘Z right after Recognize Text Again that found nothing to undo would be the confirmation's removal made worse.
    @ObservationIgnored var historyOrigin: HistoryOrigin?

    struct HistoryOrigin {
        /// The command that wrote the text, for "Undo …" / "Redo …".
        let actionName: String
        /// Swaps the page's stored text for the one before (and, the next time, back). `false` when it couldn't — the page is gone.
        let toggle: () -> Bool
    }

    /// Whether `historyOrigin` has been undone: the page holds its earlier text, and the way forward is a redo in this editor's history — not something to register again.
    @ObservationIgnored private var historyOriginIsUndone = false

    /// Host callback: the user asked to recapture (re-crop) an existing illustration. `ReviewView` opens the capture overlay seeded with the capture's rectangle.
    @ObservationIgnored var onRecaptureRequested: ((PageCapture) -> Void)?

    /// Told when where the editor is may have changed: the insertion point or the selection moved (`false`), or the text was edited (`true`). What follows the place being edited — the Line Guide — asks `readingPosition()` then.
    @ObservationIgnored var onReadingPositionChanged: ((_ byEditing: Bool) -> Void)?

    /// The selection as it was last, for `readingPosition()` while no view is attached (the text panel hidden, the iPhone's text sheet away). The beginning of the text until there has been one.
    @ObservationIgnored private var lastSelectedRange = NSRange(location: 0, length: 0)

    /// Illustrations removed from this page while the controller has been open, by capture uuid — what `reconcileCaptures(with:)` needs to bring one back when the removal is undone.
    @ObservationIgnored private var removedCaptures: [UUID: RemovedCapture] = [:]

    /// The illustrations this editor has had in its text: those the page's text referred to when it was loaded, and those inserted since. Only these are ever deleted for having left the text — a capture that was never in this editor's text (one that reached the store ahead of the text over iCloud, one appended to the stored text behind the editor) is not this editor's to judge.
    @ObservationIgnored private var editorCaptureIDs: Set<UUID> = []

    /// Everything a `PageCapture` holds, as a value that outlives the deleted model.
    private struct RemovedCapture {
        let imageData: Data?
        let thumbnailData: Data?
        let normalizedRect: CGRect
        let pixelSize: CGSize
        let isDraft: Bool
        let caption: String?
        let createdAt: Date

        init(_ capture: PageCapture) {
            imageData = capture.imageData
            thumbnailData = capture.thumbnailData
            normalizedRect = capture.normalizedRect
            pixelSize = capture.pixelSize
            isDraft = capture.isDraft
            caption = capture.caption
            createdAt = capture.createdAt
        }
    }

    /// Live statistics for the Statistics pane.
    private(set) var wordCount: Int
    private(set) var charCount: Int

    private static let saveDebounceInterval: Duration = .seconds(1)

    // MARK: - Init

    init(page: Page) {
        self.page = page
        self.displayBaseSize = PageTextStyle.displayFont.pointSize
        let display = Self.displayText(of: page)
        self.snapshot = display
        self.wordCount = TextStatistics.wordCount(of: display.string)
        self.charCount = TextStatistics.characterCount(of: display.string)
        registerCaptures(referencedIn: display)
    }

    /// The page's stored text as the editor shows it: on the display font at the current text size, tables expanded on the Mac.
    private static func displayText(of page: Page) -> NSAttributedString {
        var stored = page.attributedText
        // The blob gave nothing back although the page has text (an encoding this build can't read, a damaged file): show the plain-text mirror, the copy that is left. An empty editor here looks like an empty page, and the first keystroke would save over that last copy as well.
        if stored.length == 0, !page.plainText.isEmpty {
            stored = NSAttributedString(string: page.plainText, attributes: [.font: PageTextStyle.storageFont])
        }
        var display = RichTextArchiver.normalizedForDisplay(stored)
        #if os(macOS)
        // Tables become native NSTextTable paragraphs in the Mac editor (collapsed back to attachments on save).
        display = TextTableRendering.expandingTableAttachments(in: display, font: PageTextStyle.displayFont)
        #endif
        return display
    }

    /// Hands the page's illustrations to the store the attachment views draw from — before any view can ask — and notes which of them `display` refers to (see `editorCaptureIDs`).
    private func registerCaptures(referencedIn display: NSAttributedString) {
        let captures = page.unwrappedCaptures
        CaptureImageStore.shared.register(captures)
        if !captures.isEmpty {
            editorCaptureIDs.formUnion(Set(InlineAttachments.captureIDs(in: display)).intersection(captures.compactMap(\.uuid)))
        }
    }

    /// Shows the page's stored text again after it was swapped behind this editor by an undo or redo *of this editor's history* (`historyOrigin`). Whatever the editor held was saved before the swap. Unlike a controller built anew, the history stays — the redo that brings the other text back is in it.
    private func reloadFromPage() {
        saveTask?.cancel()
        saveTask = nil
        hasUnsavedChanges = false
        displayBaseSize = PageTextStyle.displayFont.pointSize
        let display = Self.displayText(of: page)
        registerCaptures(referencedIn: display)
        apply(display, selection: NSRange(location: 0, length: 0))
        wordCount = TextStatistics.wordCount(of: display.string)
        charCount = TextStatistics.characterCount(of: display.string)
    }

    /// Puts `historyOrigin` into the editor's history: as something to undo when called from `attach`, as the redo (and then the undo again) when called while it is being undone (redone).
    private func registerHistoryOrigin() {
        guard let origin = historyOrigin, let undoManager = activeUndoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                // What the editor holds is the text about to be swapped out; saved, it is what the way back restores.
                target.saveNow()
                guard target.historyOrigin?.toggle() == true else { return }
                target.historyOriginIsUndone.toggle()
                target.reloadFromPage()
                target.registerHistoryOrigin()
            }
        }
        undoManager.setActionName(origin.actionName)
    }

    // MARK: - Authoritative text

    /// The current editor content: the live storage while a view is attached, the snapshot otherwise.
    private var currentText: NSAttributedString {
        if let textView { return NSAttributedString(attributedString: textView.contentStorage) }
        return snapshot
    }

    private var currentPlainString: String {
        textView?.contentStorage.string ?? snapshot.string
    }

    // MARK: - View Attachment

    /// Loads the controller's content into a platform text view. Idempotent for the same view; reloads when a new view instance appears (e.g., sheet reopened).
    func attach(_ textView: PageTextView) {
        if self.textView === textView { return }
        // A previous view's content is the latest text; keep it before switching views.
        if let previous = self.textView { snapshot = NSAttributedString(attributedString: previous.contentStorage) }
        self.textView = textView
        #if os(iOS)
        // The text size may have changed while no view was attached (nothing told this controller).
        if PageTextStyle.displayFont.pointSize != displayBaseSize {
            snapshot = renormalizedToCurrentTextSize(snapshot)
        }
        #endif
        textView.contentStorage.setAttributedString(snapshot)
        // Fresh page, fresh history — but only *this editor's* history (macOS) or the view's own (iOS).
        #if os(macOS)
        editorUndoManager.removeAllActions()
        #else
        textView.undoManager?.removeAllActions()
        #endif
        // …except for what put this text here, when that was a reading of the page a moment ago. (Once undone it isn't offered again: a view that comes back later finds the earlier text, and nothing in the history to say otherwise.)
        if !historyOriginIsUndone { registerHistoryOrigin() }
        textView.selectedRange = NSRange(location: 0, length: 0)
        #if os(macOS)
        textView.scrollToBeginningOfDocument(nil)
        #else
        textView.contentOffset = .zero
        textView.contentSizeCategoryDidChange = { [weak self] in
            self?.dynamicTypeDidChange()
        }
        #endif
        CaptureImageStore.shared.actionHandler = self
        // A view begins at the top of the text.
        lastSelectedRange = NSRange(location: 0, length: 0)
        onReadingPositionChanged?(false)
    }

    #if os(iOS)
    /// `text` — normalized to `displayBaseSize` — at the current Dynamic Type body size, which becomes the new base.
    private func renormalizedToCurrentTextSize(_ text: NSAttributedString) -> NSAttributedString {
        let renormalized = RichTextArchiver.normalizedForDisplay(RichTextArchiver.normalizedForStorage(text, displayBaseSize: displayBaseSize))
        displayBaseSize = PageTextStyle.displayFont.pointSize
        return renormalized
    }

    /// Re-normalizes the live content to the current Dynamic Type body size.
    /// Display-only: `normalizedForStorage` strips sizes on save, so this never dirties the document or triggers a save.
    private func dynamicTypeDidChange() {
        let renormalized = renormalizedToCurrentTextSize(currentText)
        snapshot = renormalized
        guard let textView else { return }
        let selection = textView.selectedRange
        textView.contentStorage.setAttributedString(renormalized)
        // Undo snapshots taken before the change hold runs at the old size; restoring one would bring that size back under the new base.
        textView.undoManager?.removeAllActions()
        // What put the text here is not such a snapshot, and stays.
        if !historyOriginIsUndone { registerHistoryOrigin() }
        let location = min(selection.location, renormalized.length)
        let length = min(selection.length, renormalized.length - location)
        textView.selectedRange = NSRange(location: location, length: length)
        textView.typingAttributes = [
            .font: PageTextStyle.displayFont,
            .foregroundColor: UIColor.label
        ]
    }
    #endif

    /// Saves pending edits and severs the view link. Call before switching pages.
    func detach() {
        if let textView { snapshot = NSAttributedString(attributedString: textView.contentStorage) }
        saveNow()
        if CaptureImageStore.shared.actionHandler === self { CaptureImageStore.shared.actionHandler = nil }
        textView = nil
    }

    /// The text view is being torn down while this controller stays (same page, the panel or sheet showing it is going away): keep what it holds, save it, and let go of it. The representable's `dismantle` calls this; a view that belongs to another controller by now is ignored.
    func editorViewWillGoAway(_ view: PageTextView) {
        guard textView === view else { return }
        lastSelectedRange = view.selectedRange
        saveNow()
        snapshot = NSAttributedString(attributedString: view.contentStorage)
        textView = nil
    }

    /// Severs the view link **without saving**, dropping whatever the editor still holds. For when the page's stored text was just replaced wholesale behind the editor — read again, separated, rejoined — so the editor's content is the *old* text and saving it (what `detach()` does) would put it back over the new one.
    func detachDiscardingEdits() {
        saveTask?.cancel()
        saveTask = nil
        hasUnsavedChanges = false
        if CaptureImageStore.shared.actionHandler === self { CaptureImageStore.shared.actionHandler = nil }
        textView = nil
    }

    // MARK: - Text Change Handling

    /// Called by the view delegate on every user edit.
    func textDidChange() {
        guard textView != nil else { return }
        markEdited()
    }

    private func markEdited() {
        hasUnsavedChanges = true
        let plain = currentPlainString
        wordCount = TextStatistics.wordCount(of: plain)
        charCount = TextStatistics.characterCount(of: plain)
        scheduleDebouncedSave()
        onReadingPositionChanged?(true)
    }

    // MARK: - Where the editor is

    /// Called by the view delegate when the insertion point or the selection moved.
    func selectionDidChange() {
        guard let textView else { return }
        lastSelectedRange = textView.selectedRange
        onReadingPositionChanged?(false)
    }

    /// Puts the selection (or, with no length, the insertion point) there — in the view when one is attached, and for `readingPosition()` either way.
    func select(_ range: NSRange) {
        let length = (currentPlainString as NSString).length
        let location = min(max(range.location, 0), length)
        let clamped = NSRange(location: location, length: min(max(range.length, 0), length - location))
        lastSelectedRange = clamped
        if let textView {
            // The view's delegate reports the change.
            textView.selectedRange = clamped
        } else {
            onReadingPositionChanged?(false)
        }
    }

    /// Where the editor is: the insertion point with the text around it, or — with text selected — the two ends of the selection. Without a view, where the selection was last.
    func readingPosition() -> ReadingPosition {
        Self.readingPosition(in: currentPlainString, selection: textView?.selectedRange ?? lastSelectedRange)
    }

    /// How much of the text on each side of a place is handed over: of its own paragraph, and across paragraphs. In UTF-16 units; several times what the matcher looks at, so that punctuation and spaces don't leave it short.
    private static let positionContext = 240
    private static let widerPositionContext = 640

    /// `readingPosition()` for any text and selection. Static and pure, so that it can be tested without a text view.
    static func readingPosition(in text: String, selection: NSRange) -> ReadingPosition {
        let string = text as NSString
        let length = string.length
        var range = NSRange(location: min(max(selection.location, 0), length), length: 0)
        range.length = min(max(selection.length, 0), length - range.location)

        // A selection ends where its last word does: a triple click takes the paragraph's line break along, and its end would then be the beginning of the next paragraph.
        if range.length > 0 {
            let blank = CharacterSet.whitespacesAndNewlines
            while range.length > 0, let scalar = Unicode.Scalar(string.character(at: NSMaxRange(range) - 1)), blank.contains(scalar) { range.length -= 1 }
            while range.length > 0, let scalar = Unicode.Scalar(string.character(at: range.location)), blank.contains(scalar) {
                range.location += 1
                range.length -= 1
            }
        }

        func place(at location: Int) -> ReadingPosition.Place {
            func text(from start: Int, to end: Int) -> String {
                guard end > start else { return "" }
                // Whole characters: a cut through the middle of one (at the far end — the place itself is never inside one) would leave half of it behind.
                return string.substring(with: string.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start)))
            }
            let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
            return ReadingPosition.Place(
                before: text(from: max(paragraph.location, location - positionContext), to: location),
                after: text(from: location, to: min(NSMaxRange(paragraph), location + positionContext)),
                widerBefore: text(from: max(0, location - widerPositionContext), to: location),
                widerAfter: text(from: location, to: min(length, location + widerPositionContext)),
                fraction: length > 0 ? Double(location) / Double(length) : 0
            )
        }
        return ReadingPosition(
            start: place(at: range.location),
            end: range.length > 0 ? place(at: NSMaxRange(range)) : nil
        )
    }

    // MARK: - Saving

    private func scheduleDebouncedSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.saveDebounceInterval)
                self?.saveNow()
            } catch {
                // Task was cancelled, no action needed
            }
        }
    }

    /// Persists changes to the page and export cache immediately (no-op when clean).
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil

        guard hasUnsavedChanges else { return }
        hasUnsavedChanges = false

        // What is saved is what a view attaching later must show (see `snapshot`). One copy of the text, at save time — not per keystroke.
        let current = currentText
        if textView != nil { snapshot = current }

        // Normalize to the canonical storage font (also strips display-only colors). Attachments pass through; the setter picks RTFD when they're present.
        var storageText = RichTextArchiver.normalizedForStorage(current, displayBaseSize: displayBaseSize)
        #if os(macOS)
        // Native tables go back to the portable attachment form so iOS reads the same page.
        storageText = TextTableRendering.collapsingTables(in: storageText)
        #endif
        page.attributedText = storageText
        // The illustrations follow the text that was just written.
        if reconcileCaptures(with: current) {
            try? page.modelContext?.save()
        }

        if let document = page.document {
            // Read lastModified after the assignment above — the setter just bumped it, and that value is the cache entry's freshness fingerprint.
            TextExportCacheService.updateEntry(
                pageNumber: page.pageNumber,
                attributedText: storageText,
                pageLastModified: page.lastModified,
                in: document
            )
        }
    }

    // MARK: - Content Access

    /// Plain text of the live editor content (for cleanup range computation). Includes attachment placeholders so ranges line up with the attributed string.
    var plainText: String {
        currentPlainString
    }

    /// Live content normalized for export (copy button, share).
    var attributedTextForExport: NSAttributedString {
        RichTextArchiver.normalizedForStorage(currentText, displayBaseSize: displayBaseSize)
    }

    // MARK: - Programmatic Editing Core

    /// Applies a mutation to the content with snapshot-based undo registration.
    /// The mutation receives a working copy; if it makes no change, nothing happens.
    func performEdit(actionName: String, _ mutate: (NSMutableAttributedString) -> Void) {
        let before = currentText
        let selectionBefore = textView?.selectedRange

        let working = NSMutableAttributedString(attributedString: before)
        mutate(working)
        guard !working.isEqual(to: before) else { return }

        apply(NSAttributedString(attributedString: working), selection: selectionBefore)
        registerUndo(previous: before, previousSelection: selectionBefore, actionName: actionName)
        markEdited()
    }

    /// Replaces view + snapshot content, restoring a clamped selection.
    private func apply(_ text: NSAttributedString, selection: NSRange?) {
        snapshot = text
        guard let textView else { return }
        textView.contentStorage.setAttributedString(text)
        if let selection {
            let location = min(selection.location, text.length)
            let length = min(selection.length, text.length - location)
            textView.selectedRange = NSRange(location: location, length: length)
        }
    }

    private var activeUndoManager: UndoManager? {
        #if os(macOS)
        textView == nil ? nil : editorUndoManager
        #else
        textView?.undoManager
        #endif
    }

    private func registerUndo(previous: NSAttributedString, previousSelection: NSRange?, actionName: String) {
        guard let undoManager = activeUndoManager else { return }
        #if os(macOS)
        textView?.breakUndoCoalescing()
        #endif
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                let redoText = target.currentText
                let redoSelection = target.textView?.selectedRange
                target.apply(previous, selection: previousSelection)
                target.registerUndo(previous: redoText, previousSelection: redoSelection, actionName: actionName)
                target.markEdited()
                // The text just went back (or forward) across the removal of an illustration: its model has to follow.
                target.syncRemovedCaptures()
            }
        }
        undoManager.setActionName(actionName)
    }

    // MARK: - Formatting

    func toggleBold() {
        toggleFontTrait(actionName: String(localized: "Bold"), isBoldToggle: true)
    }

    func toggleItalic() {
        toggleFontTrait(actionName: String(localized: "Italic"), isBoldToggle: false)
    }

    func toggleUnderline() {
        toggleStyleAttribute(.underlineStyle, actionName: String(localized: "Underline"))
    }

    func toggleStrikethrough() {
        toggleStyleAttribute(.strikethroughStyle, actionName: String(localized: "Strikethrough"))
    }

    private func toggleFontTrait(actionName: String, isBoldToggle: Bool) {
        guard let textView else { return }
        let range = textView.selectedRange

        if range.length == 0 {
            // Caret only: flip the typing attributes so upcoming input is styled.
            var attributes = textView.typingAttributes
            let font = (attributes[.font] as? PlatformFont) ?? PageTextStyle.displayFont
            attributes[.font] = font.applyingTraits(
                bold: isBoldToggle ? !font.isBold : font.isBold,
                italic: isBoldToggle ? font.isItalic : !font.isItalic
            )
            textView.typingAttributes = attributes
            return
        }

        // Uniform target state decided by the first character in the selection.
        let text = currentText
        let firstFont = text.attribute(.font, at: range.location, effectiveRange: nil) as? PlatformFont
        let targetState = !(isBoldToggle ? (firstFont?.isBold ?? false) : (firstFont?.isItalic ?? false))

        performEdit(actionName: actionName) { text in
            text.enumerateAttribute(.font, in: range) { value, subrange, _ in
                let font = (value as? PlatformFont) ?? PageTextStyle.displayFont
                let newFont = font.applyingTraits(
                    bold: isBoldToggle ? targetState : font.isBold,
                    italic: isBoldToggle ? font.isItalic : targetState
                )
                text.addAttribute(.font, value: newFont, range: subrange)
            }
        }
    }

    private func toggleStyleAttribute(_ key: NSAttributedString.Key, actionName: String) {
        guard let textView else { return }
        let range = textView.selectedRange

        if range.length == 0 {
            var attributes = textView.typingAttributes
            if attributes[key] != nil {
                attributes.removeValue(forKey: key)
            } else {
                attributes[key] = NSUnderlineStyle.single.rawValue
            }
            textView.typingAttributes = attributes
            return
        }

        let currentlyOn = currentText.attribute(key, at: range.location, effectiveRange: nil) != nil

        performEdit(actionName: actionName) { text in
            if currentlyOn {
                text.removeAttribute(key, range: range)
            } else {
                text.addAttribute(key, value: NSUnderlineStyle.single.rawValue, range: range)
            }
        }
    }

    // MARK: - Text Manipulation (Remove Line Breaks, Smart Cleanup)

    func removeLineBreaks() {
        performEdit(actionName: String(localized: "Remove Line Breaks")) { text in
            #if os(macOS)
            // A table in the Mac editor is a run of paragraphs, one per cell: joining those would dissolve it (or, when the page starts with one, pour the whole page into its first cell). The line breaks are removed with the tables in their stored form — one attachment each — and the tables are laid out again afterwards.
            let collapsed = NSMutableAttributedString(attributedString: TextTableRendering.collapsingTables(in: text))
            TextManipulationService.replaceLineBreaks(in: collapsed)
            text.setAttributedString(TextTableRendering.expandingTableAttachments(in: collapsed, font: PageTextStyle.displayFont))
            #else
            TextManipulationService.replaceLineBreaks(in: text)
            #endif
        }
        saveNow()
    }

    /// Removes page numbers from the live content (Smart Cleanup), each from the part of the page it was detected on.
    func removePageNumberTokens(_ tokens: [TextManipulationService.PageNumberToken], actionName: String) {
        performEdit(actionName: actionName) { text in
            for token in tokens {
                TextManipulationService.removePageNumberToken(token, in: text)
            }
        }
        saveNow()
    }

    /// Removes a matching line from the live content (Smart Cleanup section headers).
    func removeLine(matching normalizedTarget: String, stripNumbers: Bool, actionName: String) {
        performEdit(actionName: actionName) { text in
            TextManipulationService.removeLine(matching: normalizedTarget, in: text, stripNumbers: stripNumbers)
        }
        saveNow()
    }

    // MARK: - Inline captures

    /// Inserts a reference attachment for `capture` on its own paragraph at the caret (or at the end when no view is attached), undoably, and saves.
    /// The capture must already be inserted in the model context and attached to `page`.
    func insertCapture(_ capture: PageCapture) {
        guard let id = capture.uuid else { return }
        CaptureImageStore.shared.register(capture)
        editorCaptureIDs.insert(id)

        // Clamped: a view with no selection reports `NSNotFound`, and the arithmetic below would overflow.
        let insertion = min(textView?.selectedRange.location ?? currentText.length, currentText.length)
        let font = PageTextStyle.displayFont
        let attachment = InlineAttachments.makeCaptureAttachment(captureID: id)
        let attachmentString = InlineAttachments.attributedString(for: attachment, font: font)

        performEdit(actionName: String(localized: "Insert Illustration")) { text in
            let location = min(insertion, text.length)
            // Put the image on its own line: newline before unless at a paragraph start, newline after unless one follows.
            let plain = text.string as NSString
            var prefix = ""
            var suffix = ""
            if location > 0, plain.character(at: location - 1) != 0x0A { prefix = "\n" }
            if location < plain.length, plain.character(at: location) != 0x0A { suffix = "\n" }
            let piece = NSMutableAttributedString()
            if !prefix.isEmpty { piece.append(NSAttributedString(string: prefix, attributes: [.font: font])) }
            piece.append(attachmentString)
            if !suffix.isEmpty { piece.append(NSAttributedString(string: suffix, attributes: [.font: font])) }
            text.insert(piece, at: location)
        }

        // Caret after the inserted paragraph.
        if let textView {
            let newLocation = min(insertion + 2, textView.contentStorage.length)
            textView.selectedRange = NSRange(location: newLocation, length: 0)
        }
        saveNow()
    }

    /// Replaces the pixels of an existing capture (recapture). The attachment stays in place; the store entry is refreshed — and the line the illustration is on is laid out again, because the picture may have another shape now.
    ///
    /// ⚠️ It takes both halves, each checked alone on macOS 27.4 and iOS 27.3: the attachment's view gives itself the new proportions when the store changes (`CaptureAttachmentView.reload` — the attachment's box follows its view's bounds), and the layout of its line is invalidated here. With only one of them the picture sat letterboxed in its old box until the page was opened again.
    func captureDidChange(_ capture: PageCapture) {
        CaptureImageStore.shared.register(capture)
        guard let id = capture.uuid, let textView,
              let range = InlineAttachments.range(ofCapture: id, in: textView.contentStorage),
              let layoutManager = textView.textLayoutManager,
              let contentManager = layoutManager.textContentManager,
              let start = contentManager.location(contentManager.documentRange.location, offsetBy: range.location),
              let end = contentManager.location(start, offsetBy: range.length),
              let textRange = NSTextRange(location: start, end: end) else { return }
        layoutManager.invalidateLayout(for: textRange)
    }

    private func capture(withID id: UUID) -> PageCapture? {
        page.unwrappedCaptures.first { $0.uuid == id }
    }

    // MARK: - Find

    /// Presents the platform find UI (find bar on macOS, find navigator on iOS).
    func presentFindNavigator() {
        guard let textView else { return }
        #if os(macOS)
        textView.window?.makeFirstResponder(textView)
        let sender = NSMenuItem()
        sender.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performTextFinderAction(sender)
        #else
        textView.findInteraction?.presentFindNavigator(showingReplace: false)
        #endif
    }
}

// MARK: - Capture attachment actions

extension PageTextController: CaptureAttachmentActionHandling {
    func toggleDraft(forCapture id: UUID) {
        guard let capture = capture(withID: id) else { return }
        capture.isDraft.toggle()
        capture.lastModified = Date()
        page.document?.lastModified = Date()
        CaptureImageStore.shared.update(id, isDraft: capture.isDraft)
        try? page.modelContext?.save()
    }

    func recapture(_ id: UUID) {
        guard let capture = capture(withID: id) else { return }
        onRecaptureRequested?(capture)
    }

    /// Removes the attachment from the text (undoable as a text edit) and deletes the capture model.
    ///
    /// Undo restores a *snapshot of the text*, reference included, so the model has to come back with it — otherwise the page is left pointing at an illustration that no longer exists (a blank box in the editor, "[Illustration]" in exports). The capture's contents are kept in `removedCaptures` for as long as this controller lives, and every save (`reconcileCaptures(with:)`) re-creates or re-deletes the model to match the text. Undo history doesn't outlive the controller (it is cleared when a page loads), so neither does the need.
    func removeCapture(_ id: UUID) {
        performEdit(actionName: String(localized: "Remove Illustration")) { text in
            guard let range = InlineAttachments.range(ofCapture: id, in: text) else { return }
            // Also eat one adjoining newline so the paragraph the image lived on collapses.
            var removal = range
            let plain = text.string as NSString
            if removal.upperBound < plain.length, plain.character(at: removal.upperBound) == 0x0A {
                removal.length += 1
            } else if removal.location > 0, plain.character(at: removal.location - 1) == 0x0A {
                removal.location -= 1
                removal.length += 1
            }
            text.deleteCharacters(in: removal)
        }
        if let capture = capture(withID: id) {
            removedCaptures[id] = RemovedCapture(capture)
            deleteModel(of: capture, id: id)
        }
        saveNow()
        try? page.modelContext?.save()
    }

    private func deleteModel(of capture: PageCapture, id: UUID) {
        page.document?.adjustStorageSize(by: -capture.storageBytes)
        page.captures?.removeAll { $0.uuid == id }
        page.modelContext?.delete(capture)
        CaptureImageStore.shared.remove(id)
    }

    /// After an undo or redo: saves at once, so the text and the illustrations it refers to go to disk together — a reference without its illustration (or the reverse) is exactly what this exists to prevent. (The handler has just marked the text edited, so there is something to save; the save does the reconciling.)
    private func syncRemovedCaptures() {
        guard !removedCaptures.isEmpty || !editorCaptureIDs.isEmpty else { return }
        saveNow()
        try? page.modelContext?.save()
    }

    /// Makes the page's illustrations match `text`, the editor content that was just saved: **an illustration of this editor's exists as a model exactly when the text refers to it.**
    ///
    /// "Remove Illustration" is not the only way one leaves the text — it can be selected and deleted like any character, go with a cut paragraph, or disappear when its insertion is undone. Left behind, its pixels stayed in storage, a draft kept being reported in the sidebar and in every export with nothing on screen to clear it, and Recognize Text Again put it back at the end of the page. And it comes back the same way it went: typing-undo, or redo, returns the reference, and the model with it.
    /// - Returns: whether a model was deleted or re-created.
    @discardableResult
    private func reconcileCaptures(with text: NSAttributedString) -> Bool {
        guard !removedCaptures.isEmpty || !editorCaptureIDs.isEmpty, page.modelContext != nil else { return false }
        let referenced = Set(InlineAttachments.captureIDs(in: text))
        var changed = false

        // Gone from the text: remembered (for undo), then deleted.
        for id in editorCaptureIDs where !referenced.contains(id) {
            guard let existing = capture(withID: id) else { continue }
            removedCaptures[id] = RemovedCapture(existing)
            deleteModel(of: existing, id: id)
            changed = true
        }

        for (id, removed) in removedCaptures {
            let existing = capture(withID: id)
            if referenced.contains(id), existing == nil {
                // The removal was undone: the same illustration, under the same identity the reference in the text carries.
                let restored = PageCapture(
                    page: page,
                    imageData: removed.imageData,
                    thumbnailData: removed.thumbnailData,
                    normalizedRect: removed.normalizedRect,
                    pixelSize: removed.pixelSize,
                    isDraft: removed.isDraft
                )
                restored.uuid = id
                restored.caption = removed.caption
                restored.createdAt = removed.createdAt
                page.modelContext?.insert(restored)
                page.captures?.append(restored)
                page.document?.adjustStorageSize(by: restored.storageBytes)
                CaptureImageStore.shared.register(restored)
                editorCaptureIDs.insert(id)
                changed = true
            } else if !referenced.contains(id), let existing {
                // Redone. Whatever changed about it while it was back (its draft flag) is remembered for the next undo.
                removedCaptures[id] = RemovedCapture(existing)
                deleteModel(of: existing, id: id)
                changed = true
            }
        }
        return changed
    }
}
