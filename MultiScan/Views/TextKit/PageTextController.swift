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
//  Typing undo is native to NSTextView/UITextView. Programmatic edits (formatting, Remove Line Breaks, Smart Cleanup, inserting/removing captures) register a snapshot of the text on the same undo manager, so they are steps in one history on both platforms.
//  - **macOS:** the text view uses this controller's `editorUndoManager` (handed over by `PageTextEditor`'s delegate), so clearing it on page load leaves the window's page-reorder history intact.
//  - **iOS:** the text view has its own undo manager, and **empties it whenever its storage is changed from outside**. So programmatic edits go in the way typing does, with `replace(_:withAttributedText:)`. Only loading a page, or another version of it, sets the storage.
//
//  A text view that takes over from another one for the same page (the iPhone's text sheet coming back, a change of layout) starts with an empty history, since typing steps belong to the view they were typed in. What was changed before can be taken back there in one step (`historyStart`).
//
//  ## Tables
//  A table is an attachment in the editor as it is in the stored page; its view shows the cells and, on the Mac, edits them (`TableAttachmentView.swift`). `cellTextDidChange` and `cellWasEdited` bring that into the page's saving and undo.
//
//  ## The page changes elsewhere
//  Another window can show the same page, and iCloud brings in what was written on other devices. `saved` is what the page said when this editor last read or wrote it. When the page says something else, an editor without unsaved edits takes it over (`takeOverOutsideChanges`), and one with unsaved edits brings the two together before it saves (`PageTextMerge`). It never writes its own text over one it hasn't seen.
//
//  ## Where the editor is (the Line Guide)
//  `readingPosition()` says where the insertion point is — or the two ends of the selection — with the text around it, and `onReadingPositionChanged` says when that has changed (the selection moved, or the text was edited). `LineGuideSession` finds the place on the page from that. Nothing is worked out unless it is asked for.
//
//  ## Captures
//  `insertCapture(_:)` places a reference attachment on its own paragraph at the caret; `removeCapture(_:)` deletes the attachment *and* the model; `toggleDraft(forCapture:)` flips the flag and refreshes the attachment view. The attachment views' menus reach the controller through the text view they are in (`PageTextView.controller`).
//
//  An illustration can be moved or copied to another page through the clipboard (`preparedForPasting`): that page gets an illustration of its own.
//

import SwiftUI
import SwiftData
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Tells its controller when it was used.
final class EditorUndoManager: UndoManager {
    fileprivate weak var controller: PageTextController?

    #if os(macOS)
    override func undo() {
        controller?.didHandleHistoryStep = false
        super.undo()
        controller?.historyDidStep()
    }

    override func redo() {
        controller?.didHandleHistoryStep = false
        super.redo()
        controller?.historyDidStep()
    }
    #endif
}

/// Which controller an open project's text is edited with: the one of the page on screen, or none. An object, so that the review view can own it without being updated when it changes (`ReviewView.editing`).
@Observable
final class PageTextEditing {
    var controller: PageTextController?

    init(_ controller: PageTextController? = nil) {
        self.controller = controller
    }
}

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
    @ObservationIgnored let editorUndoManager = EditorUndoManager()

    /// `false` while the history takes a step, until one of this controller's own steps says that it has taken care of the rest (see `historyDidStep`).
    @ObservationIgnored fileprivate var didHandleHistoryStep = false

    /// What this editor's history begins with, when its page's text was put there wholesale just now — read again, restored to Apple Vision's, or cleaned up together with other pages (`NavigationState.registerCleanup`; undoing that here undoes it on every page) — instead of typed: undoing past the first edit made here undoes that. `ReviewView` sets it on the controller it builds after such a replacement; `attach` puts it at the bottom of the history it has just cleared.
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
    @ObservationIgnored private var removedCaptures: [UUID: CaptureArchive] = [:]

    /// The illustrations whose pictures `CaptureImageStore` holds for this editor.
    @ObservationIgnored private var heldCaptureIDs: Set<UUID> = []

    /// The illustrations this editor has had in its text: those the page's text referred to when it was loaded, and those inserted since. Only these are ever deleted for having left the text — a capture that was never in this editor's text (one that reached the store ahead of the text over iCloud, one appended to the stored text behind the editor) is not this editor's to judge.
    @ObservationIgnored private var editorCaptureIDs: Set<UUID> = []

    /// The illustrations the clipboard refers to, from whichever page they were copied or cut. A cut one is deleted from its page with the next save, long before it is pasted into another. The text on the clipboard has only its identity.
    private static var copiedCaptures: [UUID: CaptureArchive] = [:]

    /// The page as it was when this editor last read or wrote it.
    private struct SavedState {
        var modified: Date
        let data: Data?
        let text: PageTextVersion
    }
    @ObservationIgnored private var saved: SavedState

    /// The text at the beginning of the editor's history, and whether it has been changed since: what a new text view for the same page can go back to.
    @ObservationIgnored private var historyStart: NSAttributedString
    @ObservationIgnored private var isEditedSinceHistoryStart = false

    /// `true` while a programmatic edit is being made, which reports itself.
    @ObservationIgnored private var isApplyingEdit = false

    /// Live statistics for the Statistics pane. Counted when they are asked for, and once for each state of the text: with the pane closed nobody asks, and counting a page of 30,000 characters at every key took more than half of what the key did.
    var wordCount: Int { statistics.words }
    var charCount: Int { statistics.characters }

    /// Moves with every change of the text, for whoever has asked.
    private var statisticsVersion = 0
    @ObservationIgnored private var countedStatistics: (words: Int, characters: Int)?

    private var statistics: (words: Int, characters: Int) {
        _ = statisticsVersion
        if let countedStatistics { return countedStatistics }
        // Tables count with their words, illustrations with none.
        let text = InlineAttachments.searchablePlainText(of: textView?.contentStorage ?? snapshot)
        let counted = (TextStatistics.wordCount(of: text), TextStatistics.characterCount(of: text))
        countedStatistics = counted
        return counted
    }

    /// The page's text has been saved without the project's export cache, whose entry for it is behind now. See `savePage()`.
    @ObservationIgnored private var leftCacheBehind = false

    private static let saveDebounceInterval: Duration = .seconds(1)

    // MARK: - Init

    init(page: Page) {
        self.page = page
        self.displayBaseSize = PageTextStyle.displayFont.pointSize
        let display = Self.displayText(of: page)
        self.snapshot = display
        self.historyStart = InlineAttachments.copyingTables(in: display)
        self.saved = SavedState(modified: page.lastModified, data: page.richTextData, text: PageTextVersion(display))
        registerCaptures(referencedIn: display)
        editorUndoManager.controller = self
    }

    /// The page's stored text as the editor shows it: on the display font at the current text size.
    private static func displayText(of page: Page) -> NSAttributedString {
        var stored = page.attributedText
        // The blob gave nothing back although the page has text (it is damaged in a way that decodes to nothing; one that is missing or doesn't decode at all is taken care of in `Page.attributedText`): show the plain-text mirror, the copy that is left. An empty editor here looks like an empty page, and the first keystroke would save over that last copy as well.
        if stored.length == 0, !page.plainText.isEmpty {
            stored = NSAttributedString(string: page.plainText, attributes: [.font: PageTextStyle.storageFont])
        }
        return RichTextArchiver.normalizedForDisplay(stored)
    }

    /// Hands the page's illustrations to the store the attachment views draw from — before any view can ask — and notes which of them `display` refers to (see `editorCaptureIDs`).
    private func registerCaptures(referencedIn display: NSAttributedString) {
        let captures = page.unwrappedCaptures
        captures.forEach(showPicture)
        if !captures.isEmpty {
            editorCaptureIDs.formUnion(Set(InlineAttachments.captureIDs(in: display)).intersection(captures.compactMap(\.uuid)))
        }
    }

    /// Has the store hold a capture's picture for the attachment views, or read it again.
    private func showPicture(of capture: PageCapture) {
        guard let id = capture.uuid else { return }
        if heldCaptureIDs.insert(id).inserted {
            CaptureImageStore.shared.hold(capture)
        } else {
            CaptureImageStore.shared.refresh(capture)
        }
    }

    private func updateStatistics() {
        // With nobody asking since the last change, nobody needs to be told.
        guard countedStatistics != nil else { return }
        countedStatistics = nil
        statisticsVersion += 1
    }

    /// Notes that the page and the editor say the same now.
    private func rememberSavedState(_ text: NSAttributedString) {
        saved = SavedState(modified: page.lastModified, data: page.richTextData, text: PageTextVersion(text))
    }

    /// Shows the page's stored text again after it was swapped behind this editor by an undo or redo *of this editor's history* (`historyOrigin`). Whatever the editor held was saved before the swap. Unlike a controller built anew, the history stays — the redo that brings the other text back is in it.
    private func reloadFromPage() {
        saveTask?.cancel()
        saveTask = nil
        hasUnsavedChanges = false
        displayBaseSize = PageTextStyle.displayFont.pointSize
        let display = Self.displayText(of: page)
        registerCaptures(referencedIn: display)
        load(display, selection: NSRange(location: 0, length: 0))
        beginHistory(at: display)
        rememberSavedState(display)
        updateStatistics()
    }

    private func beginHistory(at text: NSAttributedString) {
        historyStart = InlineAttachments.copyingTables(in: text)
        isEditedSinceHistoryStart = false
    }

    // MARK: - Changes from elsewhere

    /// Whether the page's text was written by someone other than this editor since it last read or wrote it.
    private func pageWasWrittenElsewhere() -> Bool {
        // The page object goes on saying what it said until its row is looked up again.
        page.refetch()
        // Compared for difference, not for order: the clocks of two devices don't agree.
        guard page.lastModified != saved.modified else { return false }
        guard page.richTextData != saved.data else {
            saved.modified = page.lastModified
            return false
        }
        return true
    }

    /// Shows what was written to the page behind this editor: in another window, or on another device whose changes just arrived. Nothing happens when nothing was. Called by the text panel when something was written, and before a programmatic edit, which can happen with no panel on screen.
    func takeOverOutsideChanges() {
        guard page.existsInStore, pageWasWrittenElsewhere() else { return }
        // Saving brings the two together.
        guard !hasUnsavedChanges else { return saveNow() }
        saveTask?.cancel()
        saveTask = nil
        displayBaseSize = PageTextStyle.displayFont.pointSize
        editorCaptureIDs = []
        let display = Self.displayText(of: page)
        registerCaptures(referencedIn: display)
        replaceHistory(with: display, selection: textView?.selectedRange ?? lastSelectedRange)
        rememberSavedState(display)
        updateStatistics()
        onReadingPositionChanged?(true)
    }

    /// Puts another version of the page's text into the editor. The history goes: its steps are for the text before.
    private func replaceHistory(with text: NSAttributedString, selection: NSRange) {
        #if os(macOS)
        textView?.closeTableCell()
        #endif
        load(text, selection: selection)
        lastSelectedRange = Self.clamped(selection, to: text.length)
        // What put the text here before isn't what is here now.
        historyOrigin = nil
        activeUndoManager?.removeAllActions()
        beginHistory(at: text)
    }

    /// The editor's unsaved text together with what was written to the page elsewhere; puts it into the editor.
    private func mergeOutsideChanges() {
        let mine = RichTextArchiver.normalizedForStorage(currentText, displayBaseSize: displayBaseSize)
        let theirs = RichTextArchiver.normalizedForStorage(Self.displayText(of: page))
        let merged = PageTextMerge.merging(theirs, into: mine, since: saved.text)
        displayBaseSize = PageTextStyle.displayFont.pointSize
        let display = RichTextArchiver.normalizedForDisplay(merged.text)
        registerCaptures(referencedIn: display)
        replaceHistory(with: display, selection: merged.moved(textView?.selectedRange ?? lastSelectedRange))
        updateStatistics()
    }

    /// Puts `historyOrigin` into the editor's history: as something to undo when called from `attach`, as the redo (and then the undo again) when called while it is being undone (redone).
    private func registerHistoryOrigin() {
        guard let origin = historyOrigin, let undoManager = activeUndoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            target.didHandleHistoryStep = true
            // What the editor holds is the text about to be swapped out; saved, it is what the way back restores.
            target.saveNow()
            guard target.historyOrigin?.toggle() == true else { return }
            target.historyOriginIsUndone.toggle()
            target.reloadFromPage()
            target.registerHistoryOrigin()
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

    /// Loads the controller's content into a platform text view. Idempotent for the same view; reloads when a new view instance appears (e.g., sheet reopened), and goes on where the one before it was.
    func attach(_ textView: PageTextView) {
        if self.textView === textView { return }
        // A previous view's content is the latest text, and its selection the latest place; keep them before switching views.
        if let previous = self.textView {
            snapshot = NSAttributedString(attributedString: previous.contentStorage)
            lastSelectedRange = previous.selectedRange
            previous.controller = nil
        }
        self.textView = textView
        textView.controller = self
        textView.tableViews.removeAllObjects()
        #if os(iOS)
        // The text size may have changed while no view was attached (nothing told this controller).
        if PageTextStyle.displayFont.pointSize != displayBaseSize {
            let oldSize = displayBaseSize
            snapshot = renormalizedToCurrentTextSize(snapshot)
            historyStart = RichTextArchiver.normalizedForDisplay(RichTextArchiver.normalizedForStorage(historyStart, displayBaseSize: oldSize))
        }
        #endif
        // Worked out first: loading the text moves the insertion point, and the view reports that.
        let place = Self.clamped(lastSelectedRange, to: snapshot.length)
        textView.contentStorage.setAttributedString(snapshot)
        // Fresh page, fresh history — but only *this editor's* history (macOS) or the view's own (iOS).
        #if os(macOS)
        editorUndoManager.removeAllActions()
        #else
        textView.undoManager?.removeAllActions()
        #endif
        // …except for what put this text here, when that was a reading of the page a moment ago. (Once undone it isn't offered again: a view that comes back later finds the earlier text, and nothing in the history to say otherwise.)
        if !historyOriginIsUndone { registerHistoryOrigin() }
        // …and the changes made since in a view that is gone now, as one step.
        if isEditedSinceHistoryStart {
            // A copy: what the step puts into the view is edited there, tables in place, and `historyStart` has to stay what it is.
            registerUndo(previous: InlineAttachments.copyingTables(in: historyStart), previousSelection: [NSRange(location: 0, length: 0)], actionName: String(localized: "Changes", comment: "Undo menu item: “Undo Changes”, for all edits made to a page's text before its editor was shown again"))
        }
        textView.selectedRange = place
        // The view is used for one page after another, and an empty text has nothing to take the style from: it kept the one of the page before, a heading's or a table's.
        if snapshot.length == 0 { textView.typingAttributes = PageTextStyle.displayAttributes }
        #if os(macOS)
        textView.scrollToBeginningOfDocument(nil)
        #else
        textView.contentOffset = .zero
        textView.contentSizeCategoryDidChange = { [weak self] in
            self?.dynamicTypeDidChange()
        }
        #endif
        if place.location > 0 {
            // Later: a view that was just made has no size yet, and nowhere to scroll to.
            Task { [weak textView] in textView?.scrollRangeToVisible(place) }
        }
        lastSelectedRange = place
        onReadingPositionChanged?(false)
    }

    private static func clamped(_ range: NSRange, to length: Int) -> NSRange {
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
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
        beginHistory(at: renormalized)
        textView.selectedRange = Self.clamped(selection, to: renormalized.length)
        textView.typingAttributes = PageTextStyle.displayAttributes
    }
    #endif

    /// Saves pending edits and severs the view link. Call before switching pages.
    func detach() {
        #if os(macOS)
        textView?.closeTableCell()
        #endif
        if let textView { snapshot = NSAttributedString(attributedString: textView.contentStorage) }
        saveNow()
        letGo()
    }

    /// The text view is being torn down while this controller stays (same page, the panel or sheet showing it is going away): keep what it holds, save it, and let go of it. `PageTextEditor` calls this when it is dismantled; a view that belongs to another controller by now is ignored.
    func editorViewWillGoAway(_ view: PageTextView) {
        guard textView === view else { return }
        #if os(macOS)
        view.closeTableCell()
        #endif
        lastSelectedRange = view.selectedRange
        saveNow()
        snapshot = NSAttributedString(attributedString: view.contentStorage)
        view.controller = nil
        textView = nil
    }

    /// Severs the view link **without saving**, dropping whatever the editor still holds. For when the page's stored text was just replaced wholesale behind the editor — read again, separated, rejoined — so the editor's content is the *old* text and saving it (what `detach()` does) would put it back over the new one.
    func detachDiscardingEdits() {
        #if os(macOS)
        // A cell left open ends its editing when its table is taken out of the view, and reports that to whoever has the view then: the editor of the new text, whose history would begin with a change to a table that isn't there.
        textView?.closeTableCell()
        #endif
        saveTask?.cancel()
        saveTask = nil
        hasUnsavedChanges = false
        letGo()
    }

    /// The end of this controller: another page, or none, is edited now.
    private func letGo() {
        textView?.controller = nil
        textView = nil
        CaptureImageStore.shared.release(heldCaptureIDs)
        heldCaptureIDs = []
        // ⚠️ Not only tidiness. This closure holds the whole `ReviewView`, which holds a controller: this one, or the one of the page before. Left in place, every page someone had opened stayed in memory with its text, and the project too, long after it was closed.
        onRecaptureRequested = nil
    }

    // MARK: - Text Change Handling

    /// Called by the view delegate on every user edit.
    func textDidChange() {
        guard textView != nil, !isApplyingEdit else { return }
        markEdited()
        #if os(iOS)
        // Typing taken back (or put back) can bring an illustration along that was cut.
        if isUndoingOrRedoing { syncRemovedCaptures() }
        #endif
    }

    private func markEdited() {
        hasUnsavedChanges = true
        isEditedSinceHistoryStart = true
        updateStatistics()
        scheduleDebouncedSave()
        onReadingPositionChanged?(true)
    }

    #if os(macOS)
    /// Undo or redo was chosen in the editor. `NSTextView` takes typing back without telling its delegate (checked on macOS 27.4): the page kept what had been undone, until something else was typed.
    fileprivate func historyDidStep() {
        guard textView != nil, !didHandleHistoryStep else { return }
        markEdited()
        syncRemovedCaptures()
    }

    /// Something was typed into a table's cell. The attachment has it already.
    func cellTextDidChange() {
        markEdited()
    }

    /// A table's cell was closed with another text than it was opened with: one step in the editor's history. Not for a table that isn't in the text any more.
    func cellWasEdited(row: Int, column: Int, of attachment: NSTextAttachment, from original: String) {
        guard textView?.range(of: attachment) != nil else { return }
        editorUndoManager.registerUndo(withTarget: self) { target in
            target.didHandleHistoryStep = true
            target.setCell(row: row, column: column, of: attachment, to: original)
        }
        editorUndoManager.setActionName(String(localized: "Edit Table", comment: "Undo menu item: “Undo Edit Table”"))
    }

    private func setCell(row: Int, column: Int, of attachment: NSTextAttachment, to text: String) {
        guard case .table(var table) = InlineAttachments.kind(of: attachment), row < table.rowCount, column < table.columnCount else { return }
        let current = table.rows[row][column]
        table.rows[row][column] = text
        InlineAttachments.setTable(table, of: attachment)
        textView?.tableViews.object(forKey: attachment)?.reload()
        cellWasEdited(row: row, column: column, of: attachment, from: current)
        markEdited()
    }
    #endif

    // MARK: - Where the editor is

    /// Called by the view delegate when the insertion point or the selection moved.
    func selectionDidChange() {
        guard let textView else { return }
        lastSelectedRange = textView.selectedRange
        onReadingPositionChanged?(false)
    }

    /// Puts the selection (or, with no length, the insertion point) there — in the view when one is attached, and for `readingPosition()` either way.
    func select(_ range: NSRange) {
        let clamped = Self.clamped(range, to: (currentPlainString as NSString).length)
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
        #if os(macOS)
        // In a table's cell: the place in the table's words, which stand in the text where the table is.
        if let textView, let cell = textView.openTableCell, let place = cell.table?.readingPlace,
           let table = cell.table?.attachment.flatMap(textView.range) {
            let text = (textView.contentStorage.string as NSString).replacingCharacters(in: table, with: place.text)
            return Self.readingPosition(in: text, selection: NSRange(location: table.location + place.selection.location, length: place.selection.length))
        }
        #endif
        return Self.readingPosition(in: currentPlainString, selection: textView?.selectedRange ?? lastSelectedRange)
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
                self?.savePage()
            } catch {
                // Task was cancelled, no action needed
            }
        }
    }

    /// Persists changes to the page immediately, and brings the project's export cache up to date with what has been saved since it last was. No-op when there is nothing of either.
    ///
    /// For when the page is left, the app goes to the background or quits, and before anything that works on the text of the whole project.
    func saveNow() {
        savePage()
        guard leftCacheBehind else { return }
        leftCacheBehind = false
        guard AppModelContainer.isStoreUsable, page.existsInStore, let document = page.document else { return }
        TextExportCacheService.catchUp(document)
        page.modelContext?.saveOrReport()
    }

    /// Persists changes to the page alone, for each pause in typing.
    ///
    /// The export cache is left as it is. It holds the text of the whole project, so writing it for one page meant a new file of 3.5 MB for a book of 489 pages, every time someone stopped to think, and with sync on all of it went to iCloud. Its entry for this page goes on having the date of the text it was made from, by which everyone who reads the cache can tell that it is behind (`TextExportCacheService.broughtUpToDate`).
    func savePage() {
        saveTask?.cancel()
        saveTask = nil

        guard hasUnsavedChanges else { return }
        // Data from a newer version of the app has arrived, and this editor is being taken down. The page must not be written in the old format on the way out.
        guard AppModelContainer.isStoreUsable else { return }
        // Deleted on another device, perhaps a moment ago. There is nothing to write to, and reading a page that is gone crashes.
        guard page.existsInStore else {
            hasUnsavedChanges = false
            return
        }
        if pageWasWrittenElsewhere() {
            // Not in the middle of an undo, whose history this empties.
            guard !isUndoingOrRedoing else { return scheduleDebouncedSave() }
            mergeOutsideChanges()
        }
        hasUnsavedChanges = false

        // What is saved is what a view attaching later must show (see `snapshot`). One copy of the text, at save time — not per keystroke.
        let current = currentText
        if textView != nil { snapshot = current }

        // Normalize to the canonical storage font (also strips display-only colors). Attachments pass through; the setter picks RTFD when they're present.
        var storageText = RichTextArchiver.normalizedForStorage(current, displayBaseSize: displayBaseSize)
        #if os(macOS)
        // None are expected: a table that is pasted becomes an attachment on the way in. One that got here all the same would be lost on iOS.
        storageText = TextTableRendering.collapsingTables(in: storageText)
        #endif
        // The setter dates the project too, which writes its whole row: as this object has it, a name given on another device would be taken back.
        page.document?.refetch()
        page.attributedText = storageText
        // The illustrations follow the text that was just written.
        reconcileCaptures(with: current)
        rememberSavedState(current)

        leftCacheBehind = true
        // Now, not at the next autosave: until it is in the store, a change from elsewhere to the same page can't be seen.
        page.modelContext?.saveOrReport()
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
    /// - Returns: whether the text changed.
    @discardableResult
    func performEdit(actionName: String, _ mutate: (NSMutableAttributedString) -> Void) -> Bool {
        #if os(macOS)
        textView?.closeTableCell()
        #endif
        takeOverOutsideChanges()
        let before = currentText
        let selectionBefore = selections

        let working = NSMutableAttributedString(attributedString: before)
        mutate(working)
        guard !working.isEqual(to: before) else { return false }

        apply(NSAttributedString(attributedString: working), selection: selectionBefore)
        registerUndo(previous: before, previousSelection: selectionBefore, actionName: actionName)
        markEdited()
        return true
    }

    /// Changes the text to `text` as an edit, restoring a clamped selection. The caller registers the step in the history.
    private func apply(_ text: NSAttributedString, selection: [NSRange]) {
        #if os(iOS)
        if let textView, let whole = textView.textRange(from: textView.beginningOfDocument, to: textView.endOfDocument) {
            // ⚠️ Without a step of UIKit's own. Next to the snapshot, the same change would be taken back twice; instead of it, UIKit's step doesn't fit the text any more when it was registered in the middle of an undo, and crashes.
            isApplyingEdit = true
            textView.undoManager?.disableUndoRegistration()
            textView.replace(whole, withAttributedText: text)
            textView.undoManager?.enableUndoRegistration()
            isApplyingEdit = false
            snapshot = text
            select(selection, in: textView)
            return
        }
        #endif
        load(text, selection: selection)
    }

    /// Puts `text` into the view's storage and the snapshot. On iOS the text view's history is empty afterwards.
    private func load(_ text: NSAttributedString, selection: [NSRange]) {
        snapshot = text
        guard let textView else { return }
        textView.contentStorage.setAttributedString(text)
        select(selection, in: textView)
        if text.length == 0 { textView.typingAttributes = PageTextStyle.displayAttributes }
    }

    private func load(_ text: NSAttributedString, selection: NSRange) {
        load(text, selection: [selection])
    }

    /// The selected ranges: on the Mac there can be several (⌘-drag, or a column with ⌥ held). Empty without a view.
    private var selections: [NSRange] {
        #if os(macOS)
        textView?.selectedRanges.map(\.rangeValue) ?? []
        #else
        textView.map { [$0.selectedRange] } ?? []
        #endif
    }

    private func select(_ ranges: [NSRange], in textView: PageTextView) {
        let ranges = ranges.map { Self.clamped($0, to: textView.contentStorage.length) }
        guard let first = ranges.first else { return }
        #if os(macOS)
        // Several insertion points aren't a selection: AppKit refuses them.
        let selected = ranges.filter { $0.length > 0 }
        textView.setSelectedRanges((selected.isEmpty ? [first] : selected).map { NSValue(range: $0) }, affinity: .downstream, stillSelecting: false)
        #else
        textView.selectedRange = first
        #endif
    }

    private var activeUndoManager: UndoManager? {
        #if os(macOS)
        textView == nil ? nil : editorUndoManager
        #else
        textView?.undoManager
        #endif
    }

    private var isUndoingOrRedoing: Bool {
        guard let undoManager = activeUndoManager else { return false }
        return undoManager.isUndoing || undoManager.isRedoing
    }

    private func registerUndo(previous: NSAttributedString, previousSelection: [NSRange], actionName: String) {
        guard let undoManager = activeUndoManager else { return }
        #if os(macOS)
        textView?.breakUndoCoalescing()
        #endif
        undoManager.registerUndo(withTarget: self) { target in
            target.didHandleHistoryStep = true
            let redoText = target.currentText
            let redoSelection = target.selections
            target.apply(previous, selection: previousSelection)
            target.registerUndo(previous: redoText, previousSelection: redoSelection, actionName: actionName)
            target.markEdited()
            // The text just went back (or forward) across the removal of an illustration: its model has to follow.
            target.syncRemovedCaptures()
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
        #if os(macOS)
        // Cells have no formatting, and what is selected in the text isn't what is being edited.
        guard textView.openTableCell == nil else { return }
        #endif
        let ranges = selections.filter { $0.length > 0 }

        guard let first = ranges.first else {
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
        let firstFont = text.attribute(.font, at: first.location, effectiveRange: nil) as? PlatformFont
        let targetState = !(isBoldToggle ? (firstFont?.isBold ?? false) : (firstFont?.isItalic ?? false))

        performEdit(actionName: actionName) { text in
            for range in ranges where range.upperBound <= text.length {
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
    }

    private func toggleStyleAttribute(_ key: NSAttributedString.Key, actionName: String) {
        guard let textView else { return }
        #if os(macOS)
        guard textView.openTableCell == nil else { return }
        #endif
        let ranges = selections.filter { $0.length > 0 }
        /// UIKit turns underlining off with a zero, and leaves the attribute there.
        func isOn(_ value: Any?) -> Bool { (value as? Int ?? 0) != 0 }

        guard let first = ranges.first else {
            var attributes = textView.typingAttributes
            if isOn(attributes[key]) {
                attributes.removeValue(forKey: key)
            } else {
                attributes[key] = NSUnderlineStyle.single.rawValue
            }
            textView.typingAttributes = attributes
            return
        }

        let currentlyOn = isOn(currentText.attribute(key, at: first.location, effectiveRange: nil))

        performEdit(actionName: actionName) { text in
            for range in ranges where range.upperBound <= text.length {
                if currentlyOn {
                    text.removeAttribute(key, range: range)
                } else {
                    text.addAttribute(key, value: NSUnderlineStyle.single.rawValue, range: range)
                }
            }
        }
    }

    // MARK: - Text Manipulation (Remove Line Breaks, Smart Cleanup)

    /// VoiceOver is told here what came of it, for all three places that have the command: with the whole text changed or none of it, it sounds the same.
    func removeLineBreaks() {
        let hasChanged = performEdit(actionName: String(localized: "Remove Line Breaks")) { text in
            TextManipulationService.replaceLineBreaks(in: text)
        }
        saveNow()
        guard page.existsInStore else { return }
        AccessibilityNotification.Announcement(hasChanged
            ? String(localized: "Line breaks removed.", comment: "VoiceOver announcement after Remove Line Breaks")
            : String(localized: "No line breaks to remove.", comment: "VoiceOver announcement after Remove Line Breaks, when nothing was changed")
        ).post()
    }

    /// Removes page numbers and headers from the live content (Smart Cleanup). What isn't there any more the way it was found is left alone.
    /// - Returns: whether anything was removed.
    @discardableResult
    func removeFurniture(_ pieces: [PageFurniture], actionName: String) -> Bool {
        let hasChanged = performEdit(actionName: actionName) { text in
            TextManipulationService.remove(pieces, from: text)
        }
        saveNow()
        return hasChanged
    }

    // MARK: - Inline captures

    /// Inserts a reference attachment for `capture` on its own paragraph at the caret (or at the end when no view is attached), undoably, and saves.
    /// The capture must already be inserted in the model context and attached to `page`.
    func insertCapture(_ capture: PageCapture) {
        guard let id = capture.uuid else { return }
        takeOverOutsideChanges()
        showPicture(of: capture)
        editorCaptureIDs.insert(id)

        var caret = 0
        performEdit(actionName: String(localized: "Insert Illustration")) { text in
            // Clamped: a view with no selection reports `NSNotFound`, and the arithmetic below would overflow. (With a table's cell open, this is the place behind the table.)
            let location = min(textView?.selectedRange.location ?? text.length, text.length)
            // Put the image on its own line: newline before unless at a paragraph start, newline after unless one follows. At the end of the text there is one only for the editor, where typing goes on under the picture.
            let plain = text.string as NSString
            let isAtEnd = location == plain.length
            let hasLineBreakAfter = !isAtEnd && plain.character(at: location) == 0x0A
            let piece = NSMutableAttributedString()
            if location > 0, plain.character(at: location - 1) != 0x0A { piece.append(NSAttributedString(string: "\n")) }
            piece.append(NSAttributedString(attachment: InlineAttachments.makeCaptureAttachment(captureID: id)))
            if isAtEnd ? textView != nil : !hasLineBreakAfter { piece.append(NSAttributedString(string: "\n")) }
            piece.addAttributes(PageTextStyle.displayAttributes, range: NSRange(location: 0, length: piece.length))
            text.insert(piece, at: location)
            // At the beginning of the line under the picture.
            caret = location + piece.length + (hasLineBreakAfter ? 1 : 0)
        }

        if let textView {
            textView.selectedRange = NSRange(location: min(caret, textView.contentStorage.length), length: 0)
            // The line may be empty, or the picture all there is to take the style from.
            textView.typingAttributes = PageTextStyle.displayAttributes
        }
        saveNow()
    }

    /// Replaces the pixels of an existing capture (recapture). The attachment stays in place; the store entry is refreshed — and the line the illustration is on is laid out again, because the picture may have another shape now.
    ///
    /// ⚠️ It takes both halves, each checked alone on macOS 27.4 and iOS 27.3: the attachment's view gives itself the new proportions when the store changes (`CaptureAttachmentView.reload` — the attachment's box follows its view's bounds), and the layout of its line is invalidated here. With only one of them the picture sat letterboxed in its old box until the page was opened again.
    func captureDidChange(_ capture: PageCapture) {
        showPicture(of: capture)
        guard let id = capture.uuid, let textView,
              let range = InlineAttachments.range(ofCapture: id, in: textView.contentStorage) else { return }
        textView.invalidateLayout(of: range)
    }

    private func capture(withID id: UUID) -> PageCapture? {
        page.unwrappedCaptures.first { $0.uuid == id }
    }

    /// `capture(withID:)` for what comes from a menu, which can be up for a while: neither the page nor the illustration was deleted elsewhere in the meantime.
    private func existingCapture(withID id: UUID) -> PageCapture? {
        guard page.existsInStore, let capture = capture(withID: id), capture.existsInStore else { return nil }
        return capture
    }

    // MARK: - Copying and pasting

    /// Called once with everything that is copied or cut: keeps the illustrations it refers to, in place of those of the last time, for `preparedForPasting`, in this page's editor or another's.
    func rememberIllustrations(in text: NSAttributedString) {
        let captures = InlineAttachments.captureIDs(in: text).compactMap(existingCapture)
        guard !captures.isEmpty else { return }
        Self.copiedCaptures = Dictionary(captures.map(CaptureArchive.init).map { ($0.uuid, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Rich text from the clipboard or a drop, as it goes into this page (see `PastedText`).
    ///
    /// Illustrations belong to a page. A reference to one of this page's stays: that is one being moved, and the save brings it back if it had been deleted (`reconcileCaptures`). For one of another page, this page gets a copy with an identity of its own. The other page keeps its illustration or, when it was cut, deletes it. A reference to nothing that can be found is left out.
    func preparedForPasting(_ pasted: NSAttributedString) -> NSAttributedString {
        let text = NSMutableAttributedString(attributedString: PastedText.prepared(pasted))
        guard page.existsInStore else { return text }
        var pieces: [(range: NSRange, copyID: UUID?)] = []
        InlineAttachments.enumerateAttachments(in: text) { attachment, range in
            guard case .capture(let id) = InlineAttachments.kind(of: attachment), capture(withID: id) == nil, removedCaptures[id] == nil else { return }
            pieces.append((range, copyCapture(withID: id)))
        }
        for piece in pieces.reversed() {
            if let copyID = piece.copyID {
                text.addAttribute(.attachment, value: InlineAttachments.makeCaptureAttachment(captureID: copyID), range: piece.range)
            } else {
                text.deleteCharacters(in: piece.range)
            }
        }
        return text
    }

    /// Gives this page an illustration like another page's.
    /// - Returns: its identity. If the text it is for doesn't get into the editor after all, the next save deletes it.
    private func copyCapture(withID id: UUID) -> UUID? {
        guard let context = page.modelContext else { return nil }
        let original = try? context.fetch(FetchDescriptor<PageCapture>(predicate: #Predicate { $0.uuid == id })).first { $0.existsInStore }
        guard let archive = original.map(CaptureArchive.init) ?? Self.copiedCaptures[id] else { return nil }
        let copy = addCapture(from: archive)
        let copyID = UUID()
        copy.uuid = copyID
        copy.lastModified = Date()
        // Where it was on the other page's scan means nothing on this one's: recapturing it starts from the whole page.
        copy.normalizedRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        showPicture(of: copy)
        editorCaptureIDs.insert(copyID)
        return copyID
    }

    private func addCapture(from archive: CaptureArchive) -> PageCapture {
        let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: archive.normalizedRect, pixelSize: .zero)
        archive.apply(to: capture)
        page.modelContext?.insert(capture)
        page.captures?.append(capture)
        page.document?.adjustStorageSize(by: capture.storageBytes)
        return capture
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

extension PageTextController {
    func toggleDraft(forCapture id: UUID) {
        guard let capture = existingCapture(withID: id) else { return }
        capture.isDraft.toggle()
        capture.lastModified = Date()
        page.document?.lastModified = Date()
        CaptureImageStore.shared.update(id, isDraft: capture.isDraft)
        page.modelContext?.saveOrReport()
    }

    func recapture(_ id: UUID) {
        guard let capture = existingCapture(withID: id) else { return }
        onRecaptureRequested?(capture)
    }

    /// Removes the attachment from the text (undoable as a text edit) and deletes the capture model.
    ///
    /// Undo restores a *snapshot of the text*, reference included, so the model has to come back with it — otherwise the page is left pointing at an illustration that no longer exists (a blank box in the editor, "[Illustration]" in exports). The capture's contents are kept in `removedCaptures` for as long as this controller lives, and every save (`reconcileCaptures(with:)`) re-creates or re-deletes the model to match the text. Undo history doesn't outlive the controller (it is cleared when a page loads), so neither does the need.
    func removeCapture(_ id: UUID) {
        guard page.existsInStore else { return }
        performEdit(actionName: String(localized: "Remove Illustration")) { text in
            InlineAttachments.removeReference(to: id, from: text)
        }
        if let capture = existingCapture(withID: id) {
            removedCaptures[id] = CaptureArchive(capture)
            deleteModel(of: capture, id: id)
        }
        saveNow()
        page.modelContext?.saveOrReport()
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
        savePage()
        page.modelContext?.saveOrReport()
    }

    /// Makes the page's illustrations match `text`, the editor content that was just saved: **an illustration of this editor's exists as a model exactly when the text refers to it.**
    ///
    /// "Remove Illustration" is not the only way one leaves the text — it can be selected and deleted like any character, go with a cut paragraph, or disappear when its insertion is undone. Left behind, its pixels stayed in storage, a draft kept being reported in the sidebar and in every export with nothing on screen to clear it, and Recognize Text Again put it back at the end of the page. And it comes back the same way it went: typing-undo, or redo, returns the reference, and the model with it.
    private func reconcileCaptures(with text: NSAttributedString) {
        guard !removedCaptures.isEmpty || !editorCaptureIDs.isEmpty else { return }
        let referenced = Set(InlineAttachments.captureIDs(in: text))

        // Gone from the text: remembered (for undo), then deleted.
        for id in editorCaptureIDs where !referenced.contains(id) {
            guard let existing = existingCapture(withID: id) else { continue }
            removedCaptures[id] = CaptureArchive(existing)
            deleteModel(of: existing, id: id)
        }

        for (id, removed) in removedCaptures {
            let existing = capture(withID: id)
            if referenced.contains(id), existing == nil {
                // The removal was undone: the same illustration, under the same identity the reference in the text carries.
                showPicture(of: addCapture(from: removed))
                editorCaptureIDs.insert(id)
            } else if !referenced.contains(id), let existing, existing.existsInStore {
                // Redone. Whatever changed about it while it was back (its draft flag) is remembered for the next undo.
                removedCaptures[id] = CaptureArchive(existing)
                deleteModel(of: existing, id: id)
            }
        }
    }
}
