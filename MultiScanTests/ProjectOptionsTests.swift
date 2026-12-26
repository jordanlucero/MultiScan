//
//  ProjectOptionsTests.swift
//  MultiScanTests
//
//  Project Options: the figures of Project Details, that Page Numbering saves what is changed and Reset takes it back, and a window that lets go of a project that is about to be deleted.
//

import CoreGraphics
import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Project Options")
struct ProjectOptionsTests {
    let container = Fixtures.container()

    @Test func theDetailsAreOfThisProjectAlone() async throws {
        let context = container.mainContext
        let document = Fixtures.makeProject(texts: ["one", "two", "three", "four"], in: context)
        // Another project with the same things in it.
        for project in [document, Fixtures.makeProject(named: "Other", texts: ["a", "b", "c", "d"], in: context)] {
            let pages = Fixtures.sortedPages(of: project)
            pages[0].isDone = true
            pages[1].isDone = true
            pages[1].sectionTitle = "Chapter 1"
            pages[2].recognitionState = .pending
            pages[3].recognitionState = .empty
            let capture = PageCapture(page: pages[0], imageData: nil, thumbnailData: nil, normalizedRect: .zero, pixelSize: .zero)
            context.insert(capture)
            context.insert(SharedScan(imageData: Data([1]), originalFileName: nil, document: project))
        }
        let newest = Date(timeIntervalSinceNow: 60)
        Fixtures.sortedPages(of: document)[2].lastModified = newest
        try context.save()

        let details = try #require(await ProjectDetails.load(ofProject: document.persistentModelID, in: container))
        #expect(details.pageCount == 4 && details.reviewedCount == 2 && details.chapterCount == 1)
        #expect(details.illustrationCount == 1 && details.separatedScanCount == 1)
        #expect(details.unreadCount == 1 && details.emptyCount == 1)
        #expect(abs(try #require(details.newestPageDate).timeIntervalSince(newest)) < 0.001)
    }

    @Test func aNameIsOnlyChangedForAnother() throws {
        let document = Fixtures.makeProject(named: "Field Notes", texts: ["one"], in: container.mainContext)
        document.lastModified = nil
        for unchanged in ["Field Notes", "  Field Notes ", "", "   "] { document.rename(to: unchanged) }
        #expect(document.name == "Field Notes" && document.lastModified == nil)
        document.rename(to: " Diary\n")
        #expect(document.name == "Diary" && document.lastModified != nil)
    }

    /// The field of a Mac window has the insertion point from the start, and the project can be renamed elsewhere while it is open.
    @Test func aNameNobodyTypedDoesNotReplaceTheProjects() {
        let document = Fixtures.makeProject(named: "Import Dec 25", texts: ["one"], in: container.mainContext)
        var draft = ProjectNameDraft()
        draft.follow(document.name)
        document.rename(to: "Diary")
        // The window is closed before the field has heard of it…
        var late = draft
        late.commit(to: document)
        #expect(document.name == "Diary" && late.text == "Diary")
        // …or after.
        draft.follow(document.name)
        #expect(draft.text == "Diary")

        // What someone has typed counts, whatever happens elsewhere meanwhile.
        draft.text = "Winter"
        document.rename(to: "Summer")
        draft.follow(document.name)
        #expect(draft.text == "Winter")
        draft.commit(to: document)
        #expect(document.name == "Winter" && !draft.isTyped)
        draft.text = "  "
        draft.commit(to: document)
        #expect(document.name == "Winter" && draft.text == "Winter")
    }

    // MARK: Page Numbering

    private func labels(_ document: Document) -> [String?] { Fixtures.sortedPages(of: document).map(\.printedPageLabel) }

    @Test func aChangeIsSavedAsItIsMade() throws {
        let document = Fixtures.makeProject(texts: ["a", "b", "c", "d"], in: container.mainContext)
        document.lastModified = nil
        let editor = PageNumberingEditor(document: document)
        // Opening the pane, and setting what is set already, changes nothing.
        editor.draft.startPage = 1
        #expect(document.lastModified == nil && !editor.canReset)

        editor.draft.isEnabled = true
        #expect(labels(document) == ["1", "2", "3", "4"] && !editor.draft.hasUnsavedChanges)
        #expect(document.modelContext?.hasChanges == false)
        editor.draft.startPage = 3
        #expect(labels(document) == ["i", "ii", "1", "2"])
        editor.draft.isEnabled = false
        #expect(!document.hasPrintedNumbering)
        // The controls are as they were, and so are the ranges they make.
        editor.draft.isEnabled = true
        #expect(labels(document) == ["i", "ii", "1", "2"])
    }

    /// "4" on the way to "42" would renumber the project.
    @Test func aTypedNumberIsSavedWhenTheTypingEnds() throws {
        let document = Fixtures.makeProject(texts: ["a", "b"], in: container.mainContext)
        let editor = PageNumberingEditor(document: document)
        editor.draft.isEnabled = true
        editor.draft.enter(4, for: .startValue)
        #expect(labels(document) == ["1", "2"] && editor.draft.hasUnsavedChanges)
        editor.draft.enter(42, for: .startValue)
        #expect(labels(document) == ["1", "2"])
        // The pane is left with the insertion point in the field.
        editor.endTyping()
        #expect(labels(document) == ["42", "43"] && !editor.draft.hasUnsavedChanges)
    }

    /// The controls hold more than is stored, and saving leaves it there.
    @Test func whatIsNotInEffectStaysInThePane() throws {
        let document = Fixtures.makeProject(texts: ["a", "b", "c", "d"], in: container.mainContext)
        let editor = PageNumberingEditor(document: document)
        editor.draft.isEnabled = true
        editor.draft.frontMatterStyle = .none
        editor.draft.additionalRanges = [ResolvedPrintedNumbering.Range(startPage: 3, style: .arabic, startValue: 1)]
        #expect(labels(document) == ["1", "2", "1", "2"])
        editor.draft.startPage = 4
        editor.follow()
        #expect(labels(document) == [nil, nil, nil, "1"] && editor.draft.additionalRanges.count == 1)
        editor.draft.startPage = 2
        #expect(labels(document) == [nil, "1", "1", "2"])
    }

    /// Numbering the controls can't express (it begins with "i" on the second page, and one page is left out) is back to the letter, whether by Reset or by hand.
    @Test func resetBringsBackTheNumberingFromBefore() throws {
        let document = Fixtures.makeProject(texts: ["a", "b", "c", "d"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        PageNumbering.startNumbering(at: pages[1], style: .roman, in: document)
        PageNumbering.setUnnumbered(true, page: pages[2], in: document)
        let (stored, before) = (document.printedNumberingData, labels(document))
        #expect(before == [nil, "i", nil, "ii"])

        let editor = PageNumberingEditor(document: document)
        #expect(!editor.canReset)
        for change in [{ editor.draft.isEnabled = false }, { editor.draft.startPage = 3 }, { editor.draft.unnumberedPages = [] }] {
            change()
            #expect(labels(document) != before && editor.canReset)
            editor.reset()
            #expect(document.printedNumberingData == stored && labels(document) == before)
            #expect(!editor.canReset && !editor.draft.hasUnsavedChanges && editor.draft.isEnabled)
        }

        editor.draft.isEnabled = false
        editor.draft.isEnabled = true
        #expect(document.printedNumberingData == stored && !editor.canReset)
        editor.draft.startPage = 3
        editor.draft.startPage = 1
        #expect(document.printedNumberingData == stored && !editor.canReset)

        // A number that is still being typed is taken back, too.
        editor.draft.enter(9, for: .startValue)
        #expect(editor.canReset)
        editor.reset()
        #expect(!editor.draft.isTyping && editor.draft.startValue == 1 && document.printedNumberingData == stored)
    }

    @Test func detectedNumbersAreSavedOnceTheyAreFound() async throws {
        // As many as it takes to be sure of them.
        let document = Fixtures.makeProject(texts: (7...18).map { "Some words that are on this page of the book, \($0) times over.\n\n\($0)" }, in: container.mainContext)
        let editor = PageNumberingEditor(document: document)
        editor.draft.isEnabled = true
        #expect(labels(document).first == "1")
        editor.draft.usesDetection = true
        #expect(editor.isSearching && !document.usesDetectedPageNumbers && editor.canReset)
        await editor.search?.value
        #expect(!editor.isSearching && !editor.foundNothing && document.usesDetectedPageNumbers)
        #expect(labels(document).first == "7" && !editor.draft.hasUnsavedChanges)

        // Off and on again, without looking a second time.
        editor.draft.usesDetection = false
        #expect(!document.usesDetectedPageNumbers && labels(document).first == "1")
        editor.draft.usesDetection = true
        #expect(!editor.isSearching && labels(document).first == "7")
        editor.reset()
        #expect(!document.hasPrintedNumbering && !editor.draft.isEnabled)

        // Opened with detected numbers, which are on the pages: there is nothing to look for.
        document.usesDetectedPageNumbers = true
        let next = PageNumberingEditor(document: document)
        next.draft.usesDetection = false
        #expect(labels(document).first == "1" && next.canReset)
        next.draft.usesDetection = true
        #expect(!next.isSearching && labels(document).first == "7")
    }

    /// Where numbers are detected the pane doesn't show the ranges, which are kept for when that is turned off.
    @Test func theRangesUnderDetectedNumbersOutlastTheSwitch() throws {
        let document = Fixtures.makeProject(texts: ["a", "b", "c", "d"], in: container.mainContext)
        PageNumbering.startNumbering(at: Fixtures.sortedPages(of: document)[2], style: .arabic, in: document)
        document.usesDetectedPageNumbers = true
        let stored = try #require(document.printedNumberingData)

        let editor = PageNumberingEditor(document: document)
        editor.draft.isEnabled = false
        #expect(!document.hasPrintedNumbering && document.printedNumberingData == nil)
        editor.draft.isEnabled = true
        #expect(document.usesDetectedPageNumbers && document.printedNumberingData == stored && !editor.canReset)

        // Also those that were set here a moment ago.
        editor.draft.usesDetection = false
        editor.draft.startPage = 2
        let changed = try #require(document.printedNumberingData)
        #expect(changed != stored)
        editor.draft.usesDetection = true
        editor.draft.isEnabled = false
        editor.draft.isEnabled = true
        #expect(document.usesDetectedPageNumbers && document.printedNumberingData == changed)
        editor.draft.usesDetection = false
        #expect(labels(document) == [nil, "1", "2", "3"] || labels(document) == ["i", "1", "2", "3"])
    }

    @Test func detectionGoesBackToOffWhenNothingIsFound() async throws {
        let document = Fixtures.makeProject(texts: ["a", "b"], in: container.mainContext)
        let editor = PageNumberingEditor(document: document)
        editor.draft.isEnabled = true
        editor.draft.usesDetection = true
        await editor.search?.value
        #expect(editor.foundNothing && !editor.draft.usesDetection && !document.usesDetectedPageNumbers)
        #expect(labels(document) == ["1", "2"])
    }

    /// The window stays open while the project is edited in its own.
    @Test func thePaneFollowsTheProject() throws {
        let document = Fixtures.makeProject(texts: ["a", "b", "c", "d"], in: container.mainContext)
        let pages = Fixtures.sortedPages(of: document)
        let editor = PageNumberingEditor(document: document)
        editor.draft.isEnabled = true
        PageNumbering.startNumbering(at: pages[1], style: .arabic, in: document)
        editor.follow()
        #expect(editor.draft.startPage == 1 && editor.draft.additionalRanges.map(\.startPage) == [2])
        // Reset doesn't take back what was done elsewhere.
        #expect(!editor.canReset && labels(document) == ["1", "1", "2", "3"])
        editor.draft.startPage = 3
        #expect(editor.canReset && labels(document) == ["i", "ii", "1", "2"])
        editor.reset()
        #expect(labels(document) == ["1", "1", "2", "3"])

        // While a number is being typed, the project changes: the number is for the page it was typed for, and the pane follows after that.
        editor.draft.enter(4, for: .startPage)
        for page in pages { page.pageNumber = 5 - page.pageNumber }
        editor.follow()
        #expect(editor.draft.startPage == 4)
        editor.endTyping()
        #expect(pages[3].printedPageLabel == "1" && pages[3].pageNumber == 1)
        #expect(editor.draft.startPage == 1 && !editor.draft.hasUnsavedChanges)
    }

    // MARK: The window

    @Test func anOptionsWindowIsAskedToLetGoOfAProjectButDoesNotShowIt() async {
        let router = AppRouter()
        let (window, project) = (UUID(), UUID())
        router.optionsWindow(window, isAbout: project)
        // A request to open the project isn't for this window.
        #expect(!router.isShowing(project))

        let closing = Task { await router.closeWindows(showing: [project]) }
        while router.closingProjects.isEmpty { await Task.yield() }
        #expect(router.closingProjects == [project])
        router.optionsWindow(window, isAbout: nil)
        await closing.value
        #expect(router.closingProjects.isEmpty)
    }
}
