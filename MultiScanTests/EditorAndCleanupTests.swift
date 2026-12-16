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

    private func removing(_ number: String, from text: String, scope: TextManipulationService.PageNumberScope) -> String {
        let mutable = NSMutableAttributedString(string: text)
        TextManipulationService.removePageNumberToken(number, in: mutable, scope: scope)
        return mutable.string
    }

    @Test func aPageNumberOnTheLastLineIsRemovedThereAndNotFromTheBody() {
        let page = "There were 42 soldiers in the square.\nMore prose here.\n42"
        #expect(removing("42", from: page, scope: .lastLine) == "There were 42 soldiers in the square.\nMore prose here.")

        // The mirror image: a number at the top, the same number further down.
        let top = "17\nHe was 17 that summer.\nThe end."
        #expect(removing("17", from: top, scope: .firstLine) == "He was 17 that summer.\nThe end.")

        // A number from the middle of the page is looked for in the middle only.
        let middle = "Chapter 349\nprose\n349\nmore prose\nPage 349"
        #expect(removing("349", from: middle, scope: .interior) == "Chapter 349\nprose\nmore prose\nPage 349")

        // Not on the line it was detected on: nothing is touched.
        #expect(removing("42", from: "There were 42 soldiers.\nThe end.", scope: .lastLine) == "There were 42 soldiers.\nThe end.")
    }

    @Test func aLineThatIsAPageNumberGoesWhole() throws {
        for line in ["Page 42", "p. 42", "- 42 -", "42", "PAGE 42."] {
            let detection = try #require(TextManipulationService.detectPageNumber(in: line, position: .lastLine, pageNumber: 1))
            #expect(removing(detection.numberText, from: "Body text\n" + line, scope: .lastLine) == "Body text", "\(line)")
            #expect(removing(detection.numberText, from: line + "\nBody text", scope: .firstLine) == "Body text", "\(line)")
        }
        // A number sharing its line with a header leaves the header.
        #expect(removing("42", from: "Chapter 1    42\nBody", scope: .firstLine) == "Chapter 1\nBody")
        #expect(removing("42", from: "42 Chapter 1\nBody", scope: .firstLine) == "Chapter 1\nBody")
    }

    @Test func blankAndIllustrationOnlyLinesDoNotCountAsTheLastLine() {
        // The analysis reads text with attachment placeholders stripped, so a trailing illustration isn't "the last line" to it either.
        let page = "Body text\n42\n\u{FFFC}\n\n"
        #expect(removing("42", from: page, scope: .lastLine) == "Body text\n\u{FFFC}\n\n")
    }

    @Test func removalCountsWindowsLineEndingsCorrectly() {
        let header = NSMutableAttributedString(string: "First line\r\nSecond line\r\nRUNNING HEADER\r\nBody stays")
        TextManipulationService.removeLine(matching: "running header", in: header, stripNumbers: true)
        #expect(header.string == "First line\r\nSecond line\r\nBody stays")

        let last = NSMutableAttributedString(string: "Body\r\nfooter")
        TextManipulationService.removeLine(matching: "footer", in: last)
        #expect(last.string == "Body")

        #expect(removing("42", from: "First\r\nSecond\r\n42", scope: .lastLine) == "First\r\nSecond")
        #expect(removing("42", from: "42\r\nFirst\r\nSecond", scope: .firstLine) == "First\r\nSecond")
    }

    @Test func removingEveryPageNumberLeavesTheSameNumbersInTheTextAlone() async throws {
        // Each page mentions its own number in its first line and carries it again, as the page number, on its last.
        let bodies = (1...4).map { "It took \($0) days to get there.\nNothing else happened on the way." }
        let document = Fixtures.makeProject(texts: zip(bodies, 1...4).map { "\($0)\n\($1)" }, in: container.mainContext)

        let cache = try #require(TextExportCacheService.loadFreshCache(from: document))
        let analysis = TextManipulationService.analyzeForSmartCleanup(cache: cache)
        let option = try #require(TextManipulationService.buildOptions(from: analysis, forPageNumber: 1).first {
            if case .removeAllPageNumbers = $0 { return true } else { return false }
        })

        SmartCleanupModel(document: document).apply(option, currentPageNumber: nil, liveController: nil)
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
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("editor-origin-\(UUID().uuidString)")))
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
