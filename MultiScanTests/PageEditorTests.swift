//
//  PageEditorTests.swift
//  MultiScanTests
//
//  The page editor with its real text view: tables and their cells, illustrations through the clipboard, what a change made elsewhere does to an open editor, and the history. The Mac's text view sits in a window that is never shown.
//

import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import MultiScan
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Pages and pieces

/// Text on the storage font, with the attachments given for each U+FFFC in it.
private func pageText(_ string: String, _ attachments: NSTextAttachment...) -> NSAttributedString {
    let text = NSMutableAttributedString()
    var remaining = attachments[...]
    for (index, piece) in string.components(separatedBy: "\u{FFFC}").enumerated() {
        if index > 0, let attachment = remaining.popFirst() { text.append(NSAttributedString(attachment: attachment)) }
        text.append(NSAttributedString(string: piece))
    }
    text.addAttribute(.font, value: PageTextStyle.storageFont, range: NSRange(location: 0, length: text.length))
    return text
}

private func table(_ rows: [[String]]) throws -> NSTextAttachment {
    try #require(InlineAttachments.makeTableAttachment(TextTableModel(rows: rows)))
}

private func tables(in text: NSAttributedString) -> [[[String]]] {
    var found: [[[String]]] = []
    InlineAttachments.enumerateAttachments(in: text) { attachment, _ in
        if case .table(let table) = InlineAttachments.kind(of: attachment) { found.append(table.rows) }
    }
    return found
}

/// An illustration on `page`, whose text is made to refer to it at its end.
private func addCapture(to page: Page, imageData: Data = Data([1, 2, 3])) throws -> PageCapture {
    let context = try #require(page.modelContext)
    let capture = PageCapture(page: page, imageData: imageData, thumbnailData: nil, normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), pixelSize: CGSize(width: 30, height: 40), isDraft: true)
    context.insert(capture)
    page.captures?.append(capture)
    let text = NSMutableAttributedString(attributedString: page.attributedText)
    InlineAttachments.appendReference(to: try #require(capture.uuid), in: text)
    page.attributedText = text
    try context.save()
    return capture
}

// MARK: - Two versions of a page

@Suite("Page text changed in two places")
struct PageTextMergeTests {
    private func merged(_ base: String, mine: String, theirs: String) -> String {
        PageTextMerge.merging(pageText(theirs), into: pageText(mine), since: PageTextVersion(pageText(base))).text.string
    }

    @Test func changesInDifferentPlacesAreBothKept() {
        #expect(merged("One two.\nThree four.", mine: "One 2.\nThree four.", theirs: "One two.\nThree 4.") == "One 2.\nThree 4.")
        #expect(merged("One two.\nThree four.", mine: "One two.\nThree 4.", theirs: "Zero.\nOne two.\nThree four.") == "Zero.\nOne two.\nThree 4.")
        #expect(merged("abc", mine: "abc", theirs: "abcd") == "abcd")
        #expect(merged("abc", mine: "abcd", theirs: "abc") == "abcd")
        #expect(merged("abc", mine: "abcd", theirs: "abcd") == "abcd")
    }

    @Test func changesInTheSamePlaceKeepBothTexts() {
        #expect(merged("First.\nSecond.\nThird.", mine: "First.\nMy second.\nThird.", theirs: "First.\nTheir second.\nThird.") == "First.\nMy second.\nTheir second.\nThird.")
        // Both went on writing at the end.
        #expect(merged("Start.", mine: "Start. Mine.", theirs: "Start. Theirs.") == "Start. Mine.\nStart. Theirs.")
        // The page was read again somewhere else.
        #expect(merged("old text", mine: "old texts", theirs: "Something new\nentirely") == "old texts\nSomething new\nentirely")
        // They emptied it: what was typed here stays, and nothing is added.
        #expect(merged("old text", mine: "old texts", theirs: "") == "old texts")
    }

    @Test func aCharacterOfTwoUnitsStaysWhole() {
        #expect(merged("a 😀 b", mine: "a 😀 b!", theirs: "a 😃 b") == "a 😃 b!")
    }

    @Test func theInsertionPointStaysAtItsPlaceInTheText() {
        let result = PageTextMerge.merging(pageText("Zero. One two."), into: pageText("One twos."), since: PageTextVersion(pageText("One two.")))
        #expect(result.text.string == "Zero. One twos.")
        #expect(result.moved(NSRange(location: 8, length: 0)) == NSRange(location: 14, length: 0))
        #expect(result.moved(NSRange(location: 0, length: 0)) == NSRange(location: 0, length: 0))
    }

    @Test func aTableChangedElsewhereIsAChange() throws {
        let base = pageText("a\n\u{FFFC}\nb", try table([["1", "2"]]))
        let mine = pageText("a\n\u{FFFC}\nb!", try table([["1", "2"]]))
        let theirs = pageText("a\n\u{FFFC}\nb", try table([["1", "3"]]))
        let result = PageTextMerge.merging(theirs, into: mine, since: PageTextVersion(base)).text
        #expect(tables(in: result) == [[["1", "3"]]])
        #expect(result.string.hasSuffix("b!"))
    }
}

// MARK: - Pasted text

@Suite("Pasted text")
struct PastedTextTests {
    private func size(_ text: NSAttributedString, at index: Int = 0) throws -> CGFloat {
        try #require(text.attribute(.font, at: index, effectiveRange: nil) as? PlatformFont).pointSize
    }

    @Test(arguments: [10.0, 13, 17, 24])
    func bodyTextBecomesBodyTextWhateverItsSize(size original: CGFloat) throws {
        let body = PlatformFont.systemFont(ofSize: original)
        let pasted = NSMutableAttributedString(string: "Heading\n", attributes: [.font: PageTextStyle.headingFont(level: 1, base: body)])
        pasted.append(NSAttributedString(string: "Ordinary text that goes on for a while.", attributes: [.font: body, .foregroundColor: PlatformColor.red]))

        let text = PastedText.prepared(pasted)
        let display = PageTextStyle.displayFont.pointSize
        #expect(try size(text, at: 20) == display)
        #expect(abs(try size(text) - display * 1.6) < 0.01)
        // Without a color of ours it is black on black in Dark Mode.
        #expect(text.attribute(.foregroundColor, at: 20, effectiveRange: nil) as? PlatformColor == PageTextStyle.displayColor)

        // And so it is stored as body text, and not smaller or larger for good.
        #expect(try size(RichTextArchiver.normalizedForStorage(text), at: 20) == PageTextStyle.storageFontSize)
    }

    @Test func aHeadingPastedByItselfStaysOne() throws {
        let heading = NSAttributedString(string: "Chapter One", attributes: [.font: PageTextStyle.headingFont(level: 1, base: PageTextStyle.displayFont)])
        #expect(abs(try size(PastedText.prepared(heading)) - PageTextStyle.displayFont.pointSize * 1.6) < 0.01)
    }

    /// Lines of text, each with its size and whether it is bold.
    private func lines(_ lines: (text: String, size: CGFloat, isBold: Bool)...) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for line in lines {
            text.append(NSAttributedString(string: line.text + "\n", attributes: [.font: PlatformFont.systemFont(ofSize: line.size).applyingTraits(bold: line.isBold, italic: false)]))
        }
        return text
    }

    /// A heading is no body text for being longer than what was copied with it.
    @Test func aHeadingLongerThanTheTextUnderItStaysOne() throws {
        let display = PageTextStyle.displayFont.pointSize
        for body in [display, PageTextStyle.storageFontSize, 16] {
            let text = PastedText.prepared(lines(("THE HISTORY OF THE SIEGE", body * 1.6, true), ("By J. S.", body, false)))
            #expect(abs(try size(text) - display * 1.6) < 0.05)
            #expect(try size(text, at: 26) == display)
        }
        // Headings of two levels, and nothing else.
        let headings = PastedText.prepared(lines(("CHAPTER THE FIRST", display * 1.6, true), ("The river", display * 1.35, true)))
        #expect(abs(try size(headings) - display * 1.6) < 0.05)
        #expect(abs(try size(headings, at: 20) - display * 1.35) < 0.05)
        // A headline on a web page.
        #expect(try size(PastedText.prepared(lines(("Lisbon falls after a siege of four months", 32, true), ("By J. S.", 14, false))), at: 44) == display)
        // Out of the Digest, with a page marker in front of the title or of the line under it.
        let title = "The History of the Siege of Lisbon", author = "By J. S. in 1989"
        for markedLine in [title, author] {
            let digest = NSMutableAttributedString(attributedString: lines((title, 28.8, true), (author, 18, false)))
            digest.insert(NSAttributedString(string: "⟨12⟩ ", attributes: [.font: PlatformFont.systemFont(ofSize: 10.8)]), at: (digest.string as NSString).range(of: markedLine).location)
            let text = PastedText.prepared(digest), string = text.string as NSString
            #expect(abs(try size(text, at: string.range(of: title).location) - display * 1.6) < 0.05)
            #expect(try size(text, at: string.range(of: author).location) == display)
        }
    }

    /// Smaller text that comes along doesn't make the body text larger.
    @Test func bodyTextFromOtherAppsIsTheMostCommonSize() throws {
        let display = PageTextStyle.displayFont.pointSize
        #expect(try size(PastedText.prepared(lines(("Ordinary text that goes on for a while.", 16, false), ("A caption", 10, false)))) == display)
        #expect(try size(PastedText.prepared(lines(("A title", 30, true), ("Ordinary text that goes on for a while.", 16, false), ("A caption", 10, false))), at: 10) == display)
        let headline = NSMutableAttributedString(attributedString: lines(("A headline with a footnote", 24, true)))
        headline.insert(NSAttributedString(string: "1", attributes: [.font: PlatformFont.systemFont(ofSize: 9)]), at: 26)
        #expect(try size(PastedText.prepared(headline)) == display)
    }

    /// The app's own form says what the body size is, whatever the text looks like and wherever it was copied.
    @Test(arguments: [13.0, 17, 23])
    func theAppsOwnFormKeepsTheSizes(size body: CGFloat) throws {
        let copied = lines(("Set larger by hand", body * 1.2, false), ("Small", body * 0.8, false))
        let data = try #require(PastedText.references(from: copied, bodySize: body))
        let text = PastedText.prepared(try #require(PastedText.text(fromReferences: data)))
        let display = PageTextStyle.displayFont.pointSize
        #expect(abs(try size(text) - display * 1.2) < 0.05)
        #expect(abs(try size(text, at: 20) - display * 0.8) < 0.05)
        // Nothing of how that was told is left in the page's text.
        #expect(text.attributes(at: 0, effectiveRange: nil).keys.allSatisfy { !$0.rawValue.contains("multiscan") })
    }

    @Test func picturesAndStickersAreLeftOutAndReferencesStay() throws {
        let photo = NSTextAttachment(data: Data([1]), ofType: "public.png")
        let id = UUID()
        let pasted = pageText("a\u{FFFC}b\u{FFFC}c\u{FFFC}", photo, InlineAttachments.makeCaptureAttachment(captureID: id), try table([["1"], ["2"]]))
        let text = PastedText.prepared(pasted)
        #expect(text.string == "ab\u{FFFC}c\u{FFFC}")
        #expect(InlineAttachments.captureIDs(in: text) == [id])
        #expect(tables(in: text).count == 1)
    }

    #if os(macOS)
    /// The Digest: no page, and a body size that can't be told from this text.
    @Test func textCopiedOutsideAPageKeepsItsSizes() throws {
        let view = PageTextView.makeScrollable(editable: false).textView
        view.textBodySize = 18
        view.contentStorage.setAttributedString(lines(("Set larger by hand", 21.6, false), ("Small", 14.4, false)))
        view.setSelectedRange(NSRange(location: 0, length: view.contentStorage.length))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let form = NSPasteboard.PasteboardType(PastedText.referencesType)
        pasteboard.declareTypes([form], owner: nil)
        #expect(view.writeSelection(to: pasteboard, type: form))
        let data = try #require(pasteboard.data(forType: form))
        let text = PastedText.prepared(try #require(PastedText.text(fromReferences: data)))
        let display = PageTextStyle.displayFont.pointSize
        #expect(abs(try size(text) - display * 1.2) < 0.05)
        #expect(abs(try size(text, at: 20) - display * 0.8) < 0.05)
    }

    @Test func aPastedTableBecomesOneOfOurs() throws {
        let native = TextTableRendering.expandingTableAttachments(in: pageText("Before\n\u{FFFC}\nAfter", try table([["Name", "Qty"], ["Bolts", "12"]])), font: PageTextStyle.storageFont)
        let text = PastedText.prepared(native)
        #expect(tables(in: text) == [[["Name", "Qty"], ["Bolts", "12"]]])
        // Not one is left: it would switch the text view to the old engine.
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            #expect((value as? NSParagraphStyle)?.textBlocks.isEmpty != false)
        }
    }

    @Test func aFrameOfOneCellIsNotATable() throws {
        let native = TextTableRendering.attributedString(for: TextTableModel(rows: [["A whole mail"]]), font: PageTextStyle.storageFont)
        let text = PastedText.prepared(native)
        #expect(tables(in: text).isEmpty)
        #expect(text.string == "A whole mail\n")
        #expect((text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.isEmpty != false)
    }
    #endif
}

// MARK: - The page changes elsewhere

@Suite("An open editor and changes from elsewhere")
struct OutsideChangeTests {
    let container = Fixtures.container()

    private func append(_ string: String, in controller: PageTextController) {
        controller.performEdit(actionName: "") { $0.append(NSAttributedString(string: string, attributes: PageTextStyle.displayAttributes)) }
    }

    @Test func anEditorWithNothingUnsavedShowsWhatWasWrittenElsewhere() {
        let page = Fixtures.sortedPages(of: Fixtures.makeProject(texts: ["original"], in: container.mainContext))[0]
        let here = PageTextController(page: page), there = PageTextController(page: page)
        append(", edited there", in: there)
        there.saveNow()

        here.takeOverOutsideChanges()
        #expect(here.plainText == "original, edited there")
        #expect(!here.hasUnsavedChanges)
        // Its own saves are no change from elsewhere.
        append("!", in: here)
        here.saveNow()
        here.takeOverOutsideChanges()
        #expect(page.plainText == "original, edited there!")
    }

    @Test func typingInAnOutdatedEditorDoesNotTakeBackWhatWasWrittenElsewhere() {
        let page = Fixtures.sortedPages(of: Fixtures.makeProject(texts: ["First.\nLast."], in: container.mainContext))[0]
        let here = PageTextController(page: page), there = PageTextController(page: page)
        // Something typed here that isn't saved yet when the other change arrives.
        append(" Typed here.", in: here)
        there.performEdit(actionName: "") { $0.insert(NSAttributedString(string: "Written there. ", attributes: PageTextStyle.displayAttributes), at: 0) }
        there.saveNow()
        here.saveNow()

        #expect(page.plainText == "Written there. First.\nLast. Typed here.")
        #expect(here.plainText == page.plainText)
        there.takeOverOutsideChanges()
        #expect(there.plainText == page.plainText)
    }

    /// What iCloud brings in is written by another context, and the page object goes on saying what it said before.
    @Test(arguments: [false, true])
    func aChangeFromAnotherDeviceIsSeen(hasUnsavedTyping: Bool) throws {
        let page = Fixtures.sortedPages(of: Fixtures.makeProject(texts: ["First.\nLast."], in: container.mainContext))[0]
        let controller = PageTextController(page: page)
        if hasUnsavedTyping { append(" Typed here.", in: controller) }

        let elsewhere = ModelContext(container)
        let same = try #require(elsewhere.model(for: page.persistentModelID) as? Page)
        same.attributedText = pageText("Written there. First.\nLast.")
        try elsewhere.save()

        controller.takeOverOutsideChanges()
        #expect(controller.plainText == "Written there. First.\nLast." + (hasUnsavedTyping ? " Typed here." : ""))
        #expect(page.plainText == controller.plainText)
    }

    @Test func savingAPageDeletedElsewhereDoesNothing() throws {
        let document = Fixtures.makeProject(texts: ["one", "two"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[1]
        _ = try addCapture(to: page)
        let id = page.persistentModelID
        let controller = PageTextController(page: page)
        append("typed", in: controller)

        // As another device does it: behind this context's back.
        let elsewhere = ModelContext(container)
        elsewhere.delete(try #require(elsewhere.model(for: id) as? Page))
        try elsewhere.save()
        try #require(!page.existsInStore)

        controller.saveNow()
        #expect(!controller.hasUnsavedChanges)
        controller.toggleDraft(forCapture: UUID())
        controller.removeCapture(UUID())
        #expect(try elsewhere.fetchCount(FetchDescriptor<Page>()) == 1)
    }

    @Test func picturesAreHeldForAsLongAsThePageIsOpen() throws {
        let document = Fixtures.makeProject(texts: ["one"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let id = try #require(try addCapture(to: page).uuid)
        let store = CaptureImageStore.shared

        let first = PageTextController(page: page), second = PageTextController(page: page)
        #expect(store.info(for: id) != nil)
        first.detach()
        // Closing a project does it twice.
        first.detach()
        #expect(store.info(for: id) != nil)
        second.detachDiscardingEdits()
        #expect(store.info(for: id) == nil)
    }
}

// MARK: - With a text view

@Suite("The page editor")
struct PageEditorTests {
    let container = Fixtures.container()

    init() {
        InlineAttachmentViewProviders.registerAll()
    }

    /// A page in an editor, the way the panel puts it there.
    private final class Editor {
        let controller: PageTextController
        let view: PageTextView
        let coordinator = PageTextEditor.Coordinator()
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
        #else
        // In the scene of the app the tests run in.
        let window = UIWindow(windowScene: UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first!)
        #endif

        init(_ page: Page) {
            controller = PageTextController(page: page)
            coordinator.controller = controller
            #if os(macOS)
            let (scrollView, textView) = PageTextView.makeScrollable(editable: true)
            view = textView
            window.isReleasedWhenClosed = false
            scrollView.frame = NSRect(x: 0, y: 0, width: 320, height: 500)
            window.contentView?.addSubview(scrollView)
            #else
            window.frame = CGRect(x: 0, y: 0, width: 320, height: 500)
            view = PageTextView.make(editable: true)
            view.frame = window.bounds
            window.addSubview(view)
            #endif
            view.delegate = coordinator
            controller.attach(view)
        }

        /// Another page in the same view, as going from page to page does.
        func show(_ page: Page) -> PageTextController {
            controller.detach()
            let next = PageTextController(page: page)
            coordinator.controller = next
            next.attach(view)
            return next
        }

        var history: UndoManager? {
            #if os(macOS)
            controller.editorUndoManager
            #else
            view.undoManager
            #endif
        }

        func type(_ text: String, at location: Int? = nil) {
            if let location { view.selectedRange = NSRange(location: location, length: 0) }
            #if os(macOS)
            view.insertText(text, replacementRange: view.selectedRange())
            // Each run of typing is a step of its own.
            view.breakUndoCoalescing()
            #else
            view.insertText(text)
            #endif
        }

        #if os(macOS)
        /// The views of the tables in sight.
        func layOut() -> [TableAttachmentView] {
            window.contentView?.layoutSubtreeIfNeeded()
            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
            var found: [TableAttachmentView] = []
            InlineAttachments.enumerateAttachments(in: view.contentStorage) { attachment, _ in
                if let table = view.tableViews.object(forKey: attachment), table.window != nil { found.append(table) }
            }
            return found
        }

        /// What a key does in the open cell.
        func press(_ command: Selector) {
            (window.firstResponder as? NSTextView)?.doCommand(by: command)
        }

        /// Types over the open cell, whose text is selected.
        func typeInCell(_ text: String) throws {
            let editor = try #require(view.openTableCell?.currentEditor() as? NSTextView)
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        #endif
    }

    private func makePages(_ texts: String...) -> [Page] {
        Fixtures.sortedPages(of: Fixtures.makeProject(texts: texts, in: container.mainContext))
    }

    // MARK: Typing and history

    @Test func programmaticEditsJoinTheTypingInOneHistory() throws {
        let page = makePages("Hello")[0]
        let editor = Editor(page)
        let history = try #require(editor.history)
        history.groupsByEvent = false
        func step(_ body: () -> Void) {
            history.beginUndoGrouping()
            body()
            history.endUndoGrouping()
        }
        step { editor.type(" there", at: 5) }
        editor.view.selectedRange = NSRange(location: 0, length: 5)
        step { editor.controller.toggleBold() }
        editor.view.selectedRange = NSRange(location: 0, length: 5)
        step { editor.controller.toggleItalic() }

        func font() -> PlatformFont? { editor.view.contentStorage.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont }
        #expect(font()?.isBold == true && font()?.isItalic == true)
        history.undo()
        #expect(font()?.isBold == true && font()?.isItalic == false)
        history.undo()
        #expect(font()?.isBold == false)
        #expect(editor.view.contentStorage.string == "Hello there")
        history.undo()
        #expect(editor.view.contentStorage.string == "Hello")
        // What was taken back is taken back on the page, too.
        editor.controller.saveNow()
        #expect(page.plainText == "Hello")
    }

    @Test func aNewViewForThePageGoesOnWhereTheLastOneWas() throws {
        let page = makePages("A page of text")[0]
        let editor = Editor(page)
        editor.type(" longer", at: 6)
        let place = editor.view.selectedRange
        #expect(place.location == 13)
        editor.controller.editorViewWillGoAway(editor.view)

        #if os(macOS)
        let next = PageTextView.makeScrollable(editable: true).textView
        #else
        let next = PageTextView.make(editable: true)
        #endif
        next.delegate = editor.coordinator
        editor.controller.attach(next)
        #expect(next.selectedRange == place)
        #expect(next.contentStorage.string == "A page longer of text")

        // What was typed in the view that is gone can still be taken back, in one step.
        #if os(macOS)
        let history = editor.controller.editorUndoManager
        #else
        let history = try #require(next.undoManager)
        #endif
        #expect(history.canUndo)
        history.undo()
        #expect(next.contentStorage.string == "A page of text")
        editor.controller.saveNow()
        #expect(page.plainText == "A page of text")
        for _ in 0..<2 {
            #expect(history.canRedo)
            history.redo()
            #expect(next.contentStorage.string == "A page longer of text")
            history.undo()
            #expect(next.contentStorage.string == "A page of text")
        }
        #expect(!history.canUndo)
    }

    /// Text that was just read again: taking that back is still there after an edit has been made on top of it.
    @Test func anEditLeavesTheReadingInTheHistory() throws {
        let page = makePages("read again")[0]
        let controller = PageTextController(page: page)
        controller.historyOrigin = PageTextController.HistoryOrigin(actionName: "Recognize Text Again") {
            page.attributedText = NSAttributedString(string: page.plainText == "as it was" ? "read again" : "as it was", attributes: [.font: PageTextStyle.storageFont])
            return true
        }
        #if os(macOS)
        let view = PageTextView.makeScrollable(editable: true).textView
        #else
        let view = PageTextView.make(editable: true)
        #endif
        #if os(macOS)
        let history = controller.editorUndoManager
        #else
        let history = try #require(view.undoManager)
        #endif
        controller.attach(view)
        // The step it registers is closed when the event that opened the page is over; the edit is a step of its own. No events come in here, so it is closed by hand.
        history.groupsByEvent = false
        while history.groupingLevel > 0 { history.endUndoGrouping() }
        history.beginUndoGrouping()
        controller.performEdit(actionName: "Edit") { $0.append(NSAttributedString(string: " and edited", attributes: PageTextStyle.displayAttributes)) }
        history.endUndoGrouping()
        #expect(history.undoActionName == "Edit")
        history.undo()
        #expect(view.contentStorage.string == "read again")
        #expect(history.undoActionName == "Recognize Text Again")
        history.undo()
        #expect(view.contentStorage.string == "as it was")
        #expect(page.plainText == "as it was")
    }

    /// The panel hidden or the iPhone's text sheet away, and the page written to by another window or device meanwhile.
    @Test func aPanelThatComesBackShowsWhatWasWrittenMeanwhile() throws {
        let document = Fixtures.makeProject(texts: ["original"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let navigationState = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("panel")))
        navigationState.setupNavigation(for: document)
        let editor = Editor(page)
        editor.controller.editorViewWillGoAway(editor.view)
        page.attributedText = pageText("written elsewhere")
        try container.mainContext.save()
        #expect(editor.controller.plainText == "original")

        let panel = RichTextSidebar(document: document, navigationState: navigationState, editing: PageTextEditing(editor.controller), cleanup: SmartCleanupModel(document: document), onApplyCleanup: { _ in })
        #if os(macOS)
        editor.window.contentView = NSHostingView(rootView: panel)
        editor.window.contentView?.layoutSubtreeIfNeeded()
        #else
        editor.window.rootViewController = UIHostingController(rootView: panel)
        editor.window.isHidden = false
        editor.window.layoutIfNeeded()
        #endif
        // At once, without waiting: the next save anywhere would bring it in as well.
        #expect(editor.controller.textView != nil)
        #expect(editor.controller.plainText == "written elsewhere")
    }

    @Test func anEmptyPageDoesNotTakeTheStyleOfThePageBefore() throws {
        let pages = makePages("Heading", "x")
        pages[0].attributedText = NSAttributedString(string: "Heading", attributes: [.font: PageTextStyle.headingFont(level: 1, base: PageTextStyle.storageFont)])
        pages[1].attributedText = NSAttributedString()
        let editor = Editor(pages[0])
        editor.view.selectedRange = NSRange(location: 3, length: 0)
        let controller = editor.show(pages[1])
        editor.type("typed")
        controller.saveNow()
        let font = try #require(pages[1].attributedText.attribute(.font, at: 0, effectiveRange: nil) as? PlatformFont)
        #expect(font.pointSize == PageTextStyle.storageFontSize)
        #expect(!font.isBold)
    }

    @Test func underliningTurnedOffWithAZeroIsOff() {
        let editor = Editor(makePages("word")[0])
        // What UIKit's own edit menu leaves behind.
        editor.view.contentStorage.addAttribute(.underlineStyle, value: 0, range: NSRange(location: 0, length: 4))
        editor.view.selectedRange = NSRange(location: 0, length: 4)
        editor.controller.toggleUnderline()
        #expect(editor.view.contentStorage.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int == NSUnderlineStyle.single.rawValue)
    }

    @Test func genmojiAreRefused() {
        #expect(!Editor(makePages("word")[0]).view.supportsAdaptiveImageGlyph)
    }

    // MARK: Illustrations

    private func insertCapture(into page: Page, at location: Int, of editor: Editor) throws {
        let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1), pixelSize: CGSize(width: 10, height: 10))
        container.mainContext.insert(capture)
        page.captures?.append(capture)
        editor.view.selectedRange = NSRange(location: location, length: 0)
        editor.controller.insertCapture(capture)
    }

    /// Wherever the insertion point was: typing goes on under the picture, and can be seen.
    @Test(arguments: [
        (text: "One two", location: 3, result: "One\n\u{FFFC}\nNEW two"),
        (text: "One two", location: 7, result: "One two\n\u{FFFC}\nNEW"),
        (text: "One\ntwo", location: 3, result: "One\n\u{FFFC}\nNEWtwo"),
        (text: "One\ntwo", location: 4, result: "One\n\u{FFFC}\nNEWtwo"),
        (text: "", location: 0, result: "\u{FFFC}\nNEW")
    ])
    func typingGoesOnUnderAnInsertedIllustration(text: String, location: Int, result: String) throws {
        let page = makePages(text)[0]
        let editor = Editor(page)
        try insertCapture(into: page, at: location, of: editor)
        editor.type("NEW")
        #expect(editor.view.contentStorage.string == result)
        let typed = (result as NSString).range(of: "NEW").location
        #expect(editor.view.contentStorage.attribute(.foregroundColor, at: typed, effectiveRange: nil) as? PlatformColor == PageTextStyle.displayColor)
    }

    @Test func removingAReferenceTakesItsLineAlong() {
        let id = UUID(), reference = InlineAttachments.makeCaptureAttachment(captureID: id)
        for (before, after) in [("a\n\u{FFFC}\nb", "a\nb"), ("a\n\u{FFFC}", "a"), ("a\n\u{FFFC}\n", "a"), ("\u{FFFC}\nb", "b"), ("a \u{FFFC} b", "a  b"), ("\u{FFFC}", ""),
                                // With a caption on its line, that stays a line of its own.
                                ("Fig. 1 \u{FFFC}\nb", "Fig. 1 \nb"), ("a\n\u{FFFC} Fig. 1", "a\n Fig. 1"),
                                ("a\n \u{FFFC} \nb", "a\nb")] {
            let text = NSMutableAttributedString(attributedString: pageText(before, reference))
            InlineAttachments.removeReference(to: id, from: text)
            #expect(text.string == after)
        }
        // So does another illustration.
        let both = NSMutableAttributedString(attributedString: pageText("a\n\u{FFFC}\u{FFFC}\nb", reference, InlineAttachments.makeCaptureAttachment(captureID: UUID())))
        InlineAttachments.removeReference(to: id, from: both)
        #expect(both.string == "a\n\u{FFFC}\nb")
    }

    @Test func anIllustrationCutFromOnePageCanBePastedIntoAnother() throws {
        let pages = makePages("First page", "Second page")
        let capture = try addCapture(to: pages[0])
        let id = try #require(capture.uuid)
        let editor = Editor(pages[0])
        let cut = editor.view.contentStorage.attributedSubstring(from: NSRange(location: 10, length: 2))
        editor.controller.rememberIllustrations(in: cut)
        editor.controller.performEdit(actionName: "") { $0.deleteCharacters(in: NSRange(location: 10, length: 2)) }
        let controller = editor.show(pages[1])
        #expect(pages[0].unwrappedCaptures.isEmpty)

        let pasted = controller.preparedForPasting(cut)
        controller.performEdit(actionName: "") { $0.append(pasted) }
        controller.saveNow()
        let moved = try #require(pages[1].unwrappedCaptures.first)
        #expect(moved.uuid != id)
        #expect(moved.imageData == Data([1, 2, 3]))
        #expect(moved.isDraft)
        // Its place on the other page's scan isn't one on this page's.
        #expect(moved.normalizedRect == CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(InlineAttachments.captureIDs(in: pages[1].attributedText) == [moved.uuid])
    }

    @Test func aCopiedIllustrationIsThePagesOwn() throws {
        let pages = makePages("First page", "Second page")
        let id = try #require(try addCapture(to: pages[0]).uuid)
        let controller = PageTextController(page: pages[1])
        let pasted = controller.preparedForPasting(pages[0].attributedText)
        let copyID = try #require(InlineAttachments.captureIDs(in: pasted).first)
        #expect(copyID != id)
        #expect(pages[0].unwrappedCaptures.count == 1)
        #expect(pages[1].unwrappedCaptures.map(\.uuid) == [copyID])

        // Back on its own page it is the same one, and one that can't be found is left out.
        #expect(InlineAttachments.captureIDs(in: PageTextController(page: pages[0]).preparedForPasting(pages[0].attributedText)) == [id])
        let unknown = controller.preparedForPasting(pageText("a\u{FFFC}b", InlineAttachments.makeCaptureAttachment(captureID: UUID())))
        #expect(unknown.string == "ab")
    }

    #if os(macOS)
    // MARK: The Mac's clipboard

    @Test func cuttingAndPastingKeepsIllustrationsAndTables() throws {
        let page = makePages("x")[0]
        let id = try #require(try addCapture(to: page).uuid)
        page.attributedText = pageText("Before\n\u{FFFC}\n\u{FFFC}\nAfter\n", InlineAttachments.makeCaptureAttachment(captureID: id), try table([["Name", "Qty"], ["Bolts", "12"]]))
        let editor = Editor(page)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let moved = NSRange(location: 0, length: 11)
        editor.view.setSelectedRange(moved)
        // The types Copy, Cut and a drag ask for.
        #expect(editor.view.writeSelection(to: pasteboard, types: editor.view.writablePasteboardTypes))
        // For other apps the table is a table.
        let rtf = try #require(pasteboard.data(forType: .rtf).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil) })
        #expect(tables(in: TextTableRendering.collapsingTables(in: rtf)) == [[["Name", "Qty"], ["Bolts", "12"]]])
        #expect(pasteboard.string(forType: .string)?.contains("Bolts\t12") == true)

        editor.view.insertText("", replacementRange: moved)
        editor.controller.saveNow()
        #expect(page.unwrappedCaptures.isEmpty)

        editor.view.setSelectedRange(NSRange(location: editor.view.contentStorage.length, length: 0))
        #expect(editor.view.readSelection(from: pasteboard, type: .rtf))
        editor.controller.saveNow()
        #expect(page.attributedText.string.hasPrefix("After\nBefore\n\u{FFFC}\n\u{FFFC}"))
        #expect(InlineAttachments.captureIDs(in: page.attributedText) == [id])
        #expect(page.unwrappedCaptures.map(\.imageData) == [Data([1, 2, 3])])
        #expect(tables(in: page.attributedText) == [[["Name", "Qty"], ["Bolts", "12"]]])
        #expect(editor.view.textLayoutManager != nil)
    }

    /// Moved within the app, everything stays as it was: the sizes, although most of the text is the heading, and the line break in a cell, which other apps get as a space.
    @Test func cuttingAndPastingKeepsSizesAndLineBreaksInCells() throws {
        let page = makePages("x")[0]
        let stored = NSMutableAttributedString(attributedString: pageText("THE HISTORY OF THE SIEGE\nBy J. S.\n\u{FFFC}\nText", try table([["Item", "Price"], ["Two\nlines", "5"]])))
        stored.addAttribute(.font, value: try #require(NSFont(name: PageTextStyle.storageFontName, size: 16)).applyingTraits(bold: true, italic: false), range: NSRange(location: 0, length: 24))
        page.attributedText = stored
        let editor = Editor(page)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let moved = NSRange(location: 0, length: 35)
        editor.view.setSelectedRange(moved)
        #expect(editor.view.writeSelection(to: pasteboard, types: editor.view.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string)?.contains("Item\tPrice\nTwo lines\t5\n") == true)
        editor.view.insertText("", replacementRange: moved)
        editor.view.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(editor.view.readSelection(from: pasteboard, type: .rtfd))
        editor.controller.saveNow()

        let text = page.attributedText
        #expect(text.string == stored.string)
        func size(at index: Int) -> CGFloat? { (text.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize }
        #expect(size(at: 0) == 16)
        #expect(size(at: 26) == PageTextStyle.storageFontSize)
        #expect(tables(in: text) == [[["Item", "Price"], ["Two\nlines", "5"]]])
    }

    @Test func illustrationsCutFromSeveralPlacesAtOnceAreAllKept() throws {
        let pages = makePages("x", "Second page\n")
        let ids = try (1...2).map { try #require(try addCapture(to: pages[0], imageData: Data([$0])).uuid) }
        pages[0].attributedText = pageText("A\n\u{FFFC}\nB\n\u{FFFC}\nC", InlineAttachments.makeCaptureAttachment(captureID: ids[0]), InlineAttachments.makeCaptureAttachment(captureID: ids[1]))
        let editor = Editor(pages[0])
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        editor.view.selectedRanges = [NSRange(location: 2, length: 1), NSRange(location: 6, length: 1)].map { NSValue(range: $0) }
        #expect(editor.view.writeSelection(to: pasteboard, types: editor.view.writablePasteboardTypes))
        editor.controller.performEdit(actionName: "") { text in
            for location in [6, 2] { text.deleteCharacters(in: NSRange(location: location, length: 1)) }
        }
        let controller = editor.show(pages[1])
        #expect(pages[0].unwrappedCaptures.isEmpty)

        editor.view.setSelectedRange(NSRange(location: editor.view.contentStorage.length, length: 0))
        #expect(editor.view.readSelection(from: pasteboard, type: .rtfd))
        controller.saveNow()
        #expect(Set(pages[1].unwrappedCaptures.map(\.imageData)) == [Data([1]), Data([2])])
        #expect(InlineAttachments.captureIDs(in: pages[1].attributedText).count == 2)
    }

    /// What was copied on an iPhone or iPad, over the shared clipboard.
    @Test func aTableCopiedOnIOSIsPastedAsATable() throws {
        let page = makePages("Page\n")[0]
        let editor = Editor(page)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("a\tb", forType: .string)
        pasteboard.setData(RichTextArchiver.rtfData(from: pageText("a\tb")), forType: .rtf)
        pasteboard.setData(RichTextArchiver.rtfdData(from: pageText("\u{FFFC}", try table([["a", "b"]]))), forType: .init(PastedText.referencesType))

        editor.view.setSelectedRange(NSRange(location: 5, length: 0))
        #expect(editor.view.readSelection(from: pasteboard, type: .rtf))
        editor.controller.saveNow()
        #expect(tables(in: page.attributedText) == [[["a", "b"]]])
    }

    @Test func everySelectedRangeIsFormatted() {
        let editor = Editor(makePages("one two three")[0])
        let ranges = [NSRange(location: 0, length: 3), NSRange(location: 8, length: 5)]
        editor.view.selectedRanges = ranges.map { NSValue(range: $0) }
        editor.controller.toggleBold()
        func isBold(_ index: Int) -> Bool { (editor.view.contentStorage.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.isBold == true }
        #expect(isBold(0) && !isBold(4) && isBold(8))
        #expect(editor.view.selectedRanges.map(\.rangeValue) == ranges)
        editor.controller.toggleUnderline()
        #expect(editor.view.contentStorage.attribute(.underlineStyle, at: 8, effectiveRange: nil) != nil)
    }

    /// Two windows: each illustration's menu goes to the page it is on.
    @Test func everyEditorKeepsItsOwnController() {
        let pages = makePages("one", "two")
        let first = Editor(pages[0]), second = Editor(pages[1])
        #expect(first.view.controller === first.controller)
        second.controller.detach()
        #expect(second.view.controller == nil)
        #expect(first.view.controller === first.controller)
    }

    // MARK: Tables

    @Test func aTableDoesNotSwitchTheViewToTheOldTextEngine() async throws {
        let pages = makePages("x", "y")
        let id = try #require(try addCapture(to: pages[0]).uuid)
        pages[0].attributedText = pageText("a\n\u{FFFC}\n\u{FFFC}\nb", InlineAttachments.makeCaptureAttachment(captureID: id), try table([["1", "2"]]))
        let editor = Editor(pages[0])
        #expect(editor.layOut().count == 1)
        // The switch takes a turn of the run loop.
        try await Task.sleep(for: .milliseconds(50))
        #expect(editor.view.textLayoutManager != nil)
        _ = editor.show(pages[1])
        #expect(editor.view.textLayoutManager != nil)
    }

    @Test func aCellIsEditedSavedAndTakenBack() throws {
        let page = makePages("x")[0]
        page.attributedText = pageText("Before\n\u{FFFC}\nAfter", try table([["Name", "Qty"], ["Bolts", "12"]]))
        let editor = Editor(page)
        let view = try #require(editor.layOut().first)
        view.enter(at: .first)
        #expect(editor.view.openTableCell?.stringValue == "Name")
        editor.press(#selector(NSResponder.insertTab(_:)))
        editor.press(#selector(NSResponder.insertNewline(_:)))
        #expect(editor.view.openTableCell?.stringValue == "12")

        // Saved while the cell is still open.
        try editor.typeInCell("144")
        editor.controller.saveNow()
        #expect(tables(in: page.attributedText) == [[["Name", "Qty"], ["Bolts", "144"]]])
        #expect(editor.controller.wordCount == 6)

        // Past the last cell, back in the text; the change is a step in the history like any other.
        editor.press(#selector(NSResponder.insertTab(_:)))
        #expect(editor.view.openTableCell == nil)
        #expect(editor.view.selectedRange() == NSRange(location: 8, length: 0))
        let history = editor.controller.editorUndoManager
        history.undo()
        editor.controller.saveNow()
        #expect(tables(in: page.attributedText) == [[["Name", "Qty"], ["Bolts", "12"]]])
        history.redo()
        editor.controller.saveNow()
        #expect(tables(in: page.attributedText) == [[["Name", "Qty"], ["Bolts", "144"]]])
    }

    /// Going back to the beginning puts the tables of then into the text, where they can be edited like any other. The way back stays what it was.
    @Test func aCellEditedAfterGoingBackCanBeTakenBackInTheNextView() throws {
        let page = makePages("x")[0]
        page.attributedText = pageText("Top\n\u{FFFC}", try table([["a", "b"]]))
        let editor = Editor(page)
        let history = editor.controller.editorUndoManager
        editor.type("Typed. ", at: 0)
        /// The panel is hidden and shown again.
        func showAgain() {
            editor.controller.editorViewWillGoAway(editor.view)
            editor.controller.attach(editor.view)
        }
        showAgain()
        history.undo()
        #expect(editor.view.contentStorage.string == "Top\n\u{FFFC}")

        try #require(editor.layOut().first).enter(at: .first)
        try editor.typeInCell("changed")
        showAgain()
        #expect(tables(in: editor.view.contentStorage) == [[["changed", "b"]]])
        history.undo()
        editor.controller.saveNow()
        #expect(tables(in: page.attributedText) == [[["a", "b"]]])
    }

    /// The page is read again while a cell is open. The change to the old table is no step in the new text's history.
    @Test func aCellLeftOpenIsNotInTheHistoryOfTheNextText() throws {
        let page = makePages("x")[0]
        page.attributedText = pageText("Top\n\u{FFFC}", try table([["a", "b"]]))
        let editor = Editor(page)
        try #require(editor.layOut().first).enter(at: .first)
        try editor.typeInCell("changed")
        page.attributedText = pageText("Read again")
        editor.controller.detachDiscardingEdits()

        let next = PageTextController(page: page)
        next.attach(editor.view)
        _ = editor.layOut()
        editor.window.makeFirstResponder(editor.view)
        #expect(!next.editorUndoManager.canUndo)
        #expect(!next.hasUnsavedChanges)
        #expect(page.attributedText.string == "Read again")
    }

    @Test func undoInTheNextCellTakesBackTheLastOne() throws {
        let page = makePages("x")[0]
        page.attributedText = pageText("\u{FFFC}", try table([["a", "b"]]))
        let editor = Editor(page)
        try #require(editor.layOut().first).enter(at: .first)
        try editor.typeInCell("changed")
        editor.press(#selector(NSResponder.insertTab(_:)))
        let inCell = try #require((editor.window.firstResponder as? NSTextView)?.undoManager)
        #expect(inCell.canUndo)
        inCell.undo()
        editor.controller.saveNow()
        #expect(tables(in: page.attributedText) == [[["a", "b"]]])
    }

    @Test func theArrowKeysGoIntoATableAndOut() throws {
        let page = makePages("x")[0]
        page.attributedText = pageText("Before\n\u{FFFC}\nAfter", try table([["1", "2"], ["3", "4"]]))
        let editor = Editor(page)
        _ = editor.layOut()
        editor.window.makeFirstResponder(editor.view)
        editor.view.setSelectedRange(NSRange(location: 6, length: 0))
        editor.view.moveDown(nil)
        #expect(editor.view.openTableCell?.stringValue == "1")
        editor.press(#selector(NSResponder.moveDown(_:)))
        #expect(editor.view.openTableCell?.stringValue == "3")
        editor.press(#selector(NSResponder.moveDown(_:)))
        #expect(editor.view.openTableCell == nil)
        editor.view.setSelectedRange(NSRange(location: 10, length: 0))
        editor.view.moveUp(nil)
        #expect(editor.view.openTableCell?.stringValue == "3")
        editor.press(#selector(NSResponder.cancelOperation(_:)))
        #expect(editor.window.firstResponder === editor.view)
    }

    @Test func textAfterATableAtTheEndIsNotTheTables() throws {
        let page = makePages("x")[0]
        page.attributedText = pageText("Top\n\u{FFFC}", try table([["1", "2"], ["3", "4"]]))
        let editor = Editor(page)
        editor.type("\nTail", at: 5)
        editor.controller.saveNow()
        #expect(tables(in: page.attributedText) == [[["1", "2"], ["3", "4"]]])
        #expect(page.attributedText.string == "Top\n\u{FFFC}\nTail")
    }

    @Test func anIllustrationCapturedInACellGoesBehindTheTable() throws {
        let page = makePages("x")[0]
        page.attributedText = pageText("Top\n\u{FFFC}\nEnd", try table([["A", "B"], ["1", "2"], ["3", "4"]]))
        let editor = Editor(page)
        try #require(editor.layOut().first).enter(at: .last)
        try editor.typeInCell("three")
        let capture = PageCapture(page: page, imageData: nil, thumbnailData: nil, normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1), pixelSize: CGSize(width: 10, height: 10))
        container.mainContext.insert(capture)
        page.captures?.append(capture)
        editor.controller.insertCapture(capture)
        #expect(tables(in: page.attributedText) == [[["A", "B"], ["1", "2"], ["three", "4"]]])
        #expect(page.attributedText.string == "Top\n\u{FFFC}\n\u{FFFC}\nEnd")
        #expect(InlineAttachments.captureIDs(in: page.attributedText) == [capture.uuid])
    }

    /// The Line Guide follows the words of the cell.
    @Test func theReadingPositionIsInTheOpenCell() throws {
        let page = makePages("x")[0]
        page.attributedText = pageText("Before\n\u{FFFC}\nAfter", try table([["Name", "Qty"], ["Bolts", "12"]]))
        let editor = Editor(page)
        try #require(editor.layOut().first).enter(at: .last)
        let start = editor.controller.readingPosition().start
        #expect(start.after == "Bolts\n")
        #expect(start.widerBefore == "Before\nName\nQty\n")
    }
    #endif

    #if os(iOS)
    // MARK: The clipboard of iPhone and iPad

    /// Other apps would get a file they can't open.
    @Test func anIllustrationCopiedWithAHeadingStaysInThisApp() throws {
        let id = UUID()
        let selected = pageText("A heading\n\u{FFFC}\nText", InlineAttachments.makeCaptureAttachment(captureID: id))
        let item = try #require(PageTextView.clipboardItem(for: selected, bodySize: PageTextStyle.storageFontSize / 1.6))
        #expect(item["com.apple.flat-rtfd"] == nil)
        #expect(item["public.plain-text"] as? String == "A heading\nText")
        let references = try #require(item[PastedText.referencesType] as? Data)
        #expect(InlineAttachments.captureIDs(in: try #require(RichTextArchiver.decodeRTFD(references))) == [id])
    }

    @Test func aTableIsCopiedAsTextForOthersAndPastedAsATable() async throws {
        let selected = pageText("Before\n\u{FFFC}\nAfter", try table([["Name", "Qty"], ["Bolts", "12"]]))
        #expect(PageTextView.clipboardItem(for: pageText("No table")) == nil)
        // Without a table, a heading: the app's own form has the sizes.
        #expect(PageTextView.clipboardItem(for: pageText("No heading"), bodySize: PageTextStyle.storageFontSize) == nil)
        #expect(PageTextView.clipboardItem(for: pageText("A heading"), bodySize: PageTextStyle.storageFontSize / 1.6)?[PastedText.referencesType] != nil)
        let item = try #require(PageTextView.clipboardItem(for: selected))
        #expect((item["public.plain-text"] as? String)?.contains("Name\tQty\nBolts\t12") == true)
        let rtf = try #require(item["public.rtf"] as? Data)
        #expect(RichTextArchiver.decodeRTF(rtf)?.string.contains("Name\tQty\nBolts\t12") == true)
        // A receiver takes this one first, and would show a file it can't open.
        #expect(item["com.apple.flat-rtfd"] == nil)

        let provider = NSItemProvider()
        for (type, value) in item {
            let data = try #require(value as? Data ?? (value as? String).map { Data($0.utf8) })
            provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { done in
                done(data, nil)
                return nil
            }
        }
        let page = makePages("Page\n")[0]
        let editor = Editor(page)
        editor.view.selectedRange = NSRange(location: 5, length: 0)
        editor.view.paste(itemProviders: [provider])
        for _ in 0..<100 where editor.view.contentStorage.length == 5 { try await Task.sleep(for: .milliseconds(20)) }
        editor.controller.saveNow()
        #expect(tables(in: page.attributedText) == [[["Name", "Qty"], ["Bolts", "12"]]])
        #expect(page.attributedText.string.hasPrefix("Page\nBefore\n\u{FFFC}\nAfter"))
    }
    #endif

    // MARK: How a table is laid out

    @Test func aTableFitsTheLineOrScrolls() {
        let font = PageTextStyle.displayFont
        let small = TableLayout(TextTableModel(rows: [["Name", "Qty"], ["Bolts", "12"]]), font: font, availableWidth: 300)
        #expect(small.size.width < 300)

        // A long text wraps, and a number beside it is never broken.
        let long = TextTableModel(rows: [["Item", "Price"], [String(repeating: "word ", count: 40), "1,234,567"]])
        let wrapped = TableLayout(long, font: font, availableWidth: 300)
        #expect(wrapped.size.width <= 300)
        #expect(wrapped.rowHeights[1] > wrapped.rowHeights[0] * 3)
        let number = TableLayout(TextTableModel(rows: [["1,234,567"]], hasHeaderRow: false), font: font, availableWidth: 300).columnWidths[0]
        #expect(wrapped.columnWidths[1] >= number)

        // Too many columns for the line: wider than it, and still not one broken number.
        let wide = TableLayout(TextTableModel(rows: [Array(repeating: "1,234,567", count: 12)], hasHeaderRow: false), font: font, availableWidth: 300)
        #expect(wide.size.width > 300)
        #expect(wide.columnWidths.allSatisfy { $0 >= number })
    }
}
