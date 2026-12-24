//
//  EditorAndCleanupTests.swift
//  MultiScanTests
//
//  Two places where the wrong text could be written without anyone asking for it: Smart Cleanup removing a number or a line other than the one it found, and the editor being handed an old copy of a page when its text view comes back.
//

import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Smart Cleanup removes what it found")
struct SmartCleanupRemovalTests {
    let container = Fixtures.container()

    /// `current` without what was found at `piece` on a line of `analyzed`, an earlier version of the same page.
    private func removing(_ piece: String, onLine line: Int, of analyzed: String, from current: String? = nil) -> String {
        let mutable = NSMutableAttributedString(string: current ?? analyzed)
        TextManipulationService.remove([Fixtures.furniture(piece, onLine: line, of: analyzed)], from: mutable)
        return mutable.string
    }

    @Test func aPageNumberIsRemovedWhereItWasFoundAndNotFromTheBody() {
        #expect(removing("42", onLine: 2, of: "There were 42 soldiers in the square.\nMore prose here.\n42") == "There were 42 soldiers in the square.\nMore prose here.")
        #expect(removing("17", onLine: 0, of: "17\nHe was 17 that summer.\nThe end.") == "He was 17 that summer.\nThe end.")
        #expect(removing("349", onLine: 2, of: "Chapter 349\nprose\n349\nmore prose\nPage 349") == "Chapter 349\nprose\nmore prose\nPage 349")
    }

    /// Between the analysis and the edit the page can have been worked on. What was found is found again where it has moved to — and if it isn't there the way it was, nothing is touched.
    @Test func aPageThatHasChangedSinceKeepsEverythingElse() {
        let analyzed = "THE GREAT BOOK 42\nThere were 42 soldiers in the square.\nMore prose here.\n42"
        // Something typed in between: the number at the foot is still the one at the foot.
        #expect(removing("42", onLine: 3, of: analyzed, from: "THE GREAT BOOK 42\nA new paragraph.\nThere were 42 soldiers in the square.\nMore prose here.\n42") == "THE GREAT BOOK 42\nA new paragraph.\nThere were 42 soldiers in the square.\nMore prose here.")
        #expect(removing("42", onLine: 0, of: analyzed, from: "Inserted above.\n" + analyzed) == "Inserted above.\nTHE GREAT BOOK\nThere were 42 soldiers in the square.\nMore prose here.\n42")
        // Already gone, or corrected: the 42 in the text is not it.
        let gone = "THE GREAT BOOK 42\nThere were 42 soldiers in the square.\nMore prose here."
        #expect(removing("42", onLine: 3, of: analyzed, from: gone) == gone)
        let corrected = "THE GREAT BOOK 43\nThere were 42 soldiers in the square."
        #expect(removing("42", onLine: 0, of: analyzed, from: corrected) == corrected)
        #expect(removing("THE GREAT BOOK", onLine: 0, of: analyzed, from: "THE GRAND BOOK 42\nBody") == "THE GRAND BOOK 42\nBody")
    }

    /// The analysis reads a page's plain text, which has no placeholders for illustrations; the text an edit is made in does.
    @Test func illustrationsStayWhereTheyAre() {
        let analyzed = "Body text\n42\n"
        #expect(removing("42", onLine: 1, of: analyzed, from: "\u{FFFC}\nBody text\n42\n\u{FFFC}\n") == "\u{FFFC}\nBody text\n\u{FFFC}\n")
        // Put beside the number: the number goes, the line stays for the illustration.
        #expect(removing("42", onLine: 1, of: analyzed, from: "Body text\n42 \u{FFFC}\n") == "Body text\n\u{FFFC}\n")
    }

    @Test func removingEveryPageNumberLeavesTheSameNumbersInTheTextAlone() async throws {
        // Each page mentions its own number in its first line and carries it again, as the page number, on its last.
        let bodies = (1...4).map { "It took \($0) days to get there.\n\(Fixtures.prose($0, sentences: 1)[0])" }
        let document = Fixtures.makeProject(texts: zip(bodies, 1...4).map { "\($0)\n\($1)" }, in: container.mainContext)

        let model = SmartCleanupModel(document: document)
        let structure = try #require(await model.structure())
        let option = try #require(SmartCleanupOption.options(from: structure, forPage: 1, labels: document.pageLabels()).first { $0.id == "numbers" })

        model.apply(option, currentPageNumber: 1, liveController: nil)
        model.scheduleAnalysis(forPage: nil)
        #expect(Fixtures.sortedPages(of: document).map(\.plainText) == bodies)
    }
}

#if os(macOS)
@Suite("Editor views coming and going")
struct EditorViewLifetimeTests {
    let container = Fixtures.container()

    private func type(_ text: String, into view: PageTextView, of controller: PageTextController, atEnd: Bool = false) {
        let location = atEnd ? view.contentStorage.length : 0
        view.contentStorage.replaceCharacters(in: NSRange(location: location, length: 0), with: text)
        controller.textDidChange()
    }

    @Test func whatIsSavedIsWhatALaterViewWillBeGiven() {
        let document = Fixtures.makeProject(texts: ["original"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let controller = PageTextController(page: page)
        let editor = PageTextView.makeScrollable(editable: true)
        controller.attach(editor.textView)

        type("TYPED ", into: editor.textView, of: controller)
        controller.saveNow()

        #expect(page.plainText == "TYPED original")
        // The copy a view attaching later is loaded from. It used to stay at "original" until the page was left.
        #expect(controller.snapshot.string == "TYPED original")
    }

    @Test func aViewThatGoesAwayHandsItsTextToTheNextOne() {
        let document = Fixtures.makeProject(texts: ["original"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let controller = PageTextController(page: page)
        let first = PageTextView.makeScrollable(editable: true)
        controller.attach(first.textView)

        // Typed, not yet saved (the debounce hasn't fired), and the panel goes away.
        type("TYPED ", into: first.textView, of: controller)
        controller.editorViewWillGoAway(first.textView)
        #expect(page.plainText == "TYPED original")
        #expect(controller.textView == nil)

        // The panel comes back with a new text view for the same page.
        let second = PageTextView.makeScrollable(editable: true)
        controller.attach(second.textView)
        #expect(second.textView.string == "TYPED original")

        // And what is typed there builds on it, instead of replacing it with the page as it was first opened.
        type("!", into: second.textView, of: controller, atEnd: true)
        controller.saveNow()
        #expect(page.plainText == "TYPED original!")

        // A view that is no longer this controller's says nothing.
        controller.editorViewWillGoAway(first.textView)
        #expect(controller.textView === second.textView)
    }

    @Test func theEditorsHistoryStartsWithTheReadingThatPutItsTextThere() async throws {
        let document = Fixtures.makeProject(texts: ["typed by hand"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("editor-origin")))
        state.setupNavigation(for: document)

        // The page's text is replaced by a reading (Apple Vision's, put back), and the editor is built on the result — what `ReviewView` does.
        page.visionTranscript = "vision reading"
        let replaced = try await PageRecognitionService.restoreVisionText(page)
        let replacement = state.registerTextReplacement(of: page, replacing: replaced, actionName: "Recognize Text Again")
        let controller = PageTextController(page: page)
        controller.historyOrigin = PageTextController.HistoryOrigin(actionName: replacement.actionName) {
            state.toggleFromEditor(replacement)
        }
        let editor = PageTextView.makeScrollable(editable: true)
        controller.attach(editor.textView)

        // ⌘Z in the editor right after reading the page again finds something to undo.
        let history = controller.editorUndoManager
        #expect(history.canUndo)
        #expect(history.undoActionName == "Recognize Text Again")

        // Typed into the new text, not saved yet — then undone all the way back.
        type("TYPED ", into: editor.textView, of: controller)
        history.undo()
        #expect(page.plainText == "typed by hand")
        #expect(editor.textView.string == "typed by hand")
        #expect(!history.canUndo)

        // The way forward is in the same history, and brings back what was there — the typing included.
        #expect(history.redoActionName == "Recognize Text Again")
        history.redo()
        #expect(page.plainText == "TYPED vision reading")
        #expect(editor.textView.string == "TYPED vision reading")
        #expect(history.canUndo)

        // Undone, and the panel goes away and comes back: the earlier text, with nothing to say it was ever otherwise.
        history.undo()
        controller.editorViewWillGoAway(editor.textView)
        let later = PageTextView.makeScrollable(editable: true)
        controller.attach(later.textView)
        #expect(later.textView.string == "typed by hand")
        #expect(!history.canUndo)
    }
}
#endif

@Suite("Read is not edited")
struct ReadVersusEditedTests {
    let container = Fixtures.container()

    @Test func aPageThatWasOnlyReadAgainDoesNotCountAsEdited() {
        let document = Fixtures.makeProject(texts: ["as imported"], in: container.mainContext)
        let page = Fixtures.sortedPages(of: document)[0]
        page.createdAt = Date(timeIntervalSinceNow: -3600)
        page.lastModified = page.createdAt
        #expect(!page.hasBeenEditedOrReviewed)

        // Writing text moves `lastModified` — whoever writes it.
        page.attributedText = NSAttributedString(string: "typed by hand")
        #expect(page.isTextEditedSinceRead)
        #expect(page.hasBeenEditedOrReviewed)

        // A reading of the image says so, and the page is unedited again…
        page.attributedText = NSAttributedString(string: "read again")
        page.markTextAsRead()
        #expect(!page.isTextEditedSinceRead)
        #expect(!page.hasBeenEditedOrReviewed)

        // …until it is reviewed or edited.
        page.isDone = true
        #expect(page.hasBeenEditedOrReviewed)
    }
}
