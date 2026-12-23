//
//  ChapterTitleTests.swift
//  MultiScanTests
//
//  Naming a chapter in the page list: the "Chapter N" a new chapter is marked with, the typing state `NavigationState` keeps for the lists, the review badge's counts, and what the on-device model is shown when it is asked for names (`ChapterTitleSuggester`: the opening page and the one after it, and Smart Cleanup's repeated lines sorted into the chapter's and the document's). The model itself isn't asked here.
//

import CoreGraphics
import Foundation
import SwiftData
import Testing
@testable import MultiScan

@Suite("Chapter titles")
struct ChapterTitleTests {
    let container = Fixtures.container()

    private func makeState(texts: [String] = ["a", "b", "c", "d", "e", "f", "g", "h"]) -> (NavigationState, Document, [Page]) {
        let document = Fixtures.makeProject(named: "The Great Book", texts: texts, in: container.mainContext)
        let state = NavigationState(settings: NavigationSettings(defaults: Fixtures.defaults("chapter-titles-\(UUID().uuidString)")))
        state.setupNavigation(for: document)
        return (state, document, Fixtures.sortedPages(of: document))
    }

    // MARK: Marking and typing

    /// A new chapter is "Chapter N", N counting the chapters that begin before it — whatever they are called.
    @Test func aNewChapterIsNumberedAfterTheChaptersBeforeIt() {
        let (state, _, pages) = makeState()
        pages[2].sectionTitle = "The River Bank"
        pages[5].sectionTitle = ChapterSections.defaultTitle(forChapterNumber: 2)

        #expect(ChapterSections.defaultChapterNumber(forChapterStartingAt: pages[0], in: pages) == 1)
        #expect(ChapterSections.defaultChapterNumber(forChapterStartingAt: pages[4], in: pages) == 2)
        #expect(ChapterSections.defaultChapterNumber(forChapterStartingAt: pages[7], in: pages) == 3)
        // A page that already opens a chapter counts the ones before it, not itself.
        #expect(ChapterSections.defaultChapterNumber(forChapterStartingAt: pages[5], in: pages) == 2)

        state.beginTitlingChapter(at: pages[7])
        #expect(pages[7].sectionTitle == ChapterSections.defaultTitle(forChapterNumber: 3))
        #expect(pages[7].sectionTitleIsAutomatic == false)
        #expect(state.chapterBeingTitled == pages[7].persistentModelID)
    }

    /// Editing an existing chapter's title starts the typing and leaves the title alone until something is typed.
    @Test func typingBeginsWithoutChangingATitleThatIsThere() {
        let (state, _, pages) = makeState()
        pages[2].sectionTitle = "The River Bank"
        state.beginTitlingChapter(at: pages[2], reveal: false)
        #expect(pages[2].sectionTitle == "The River Bank")
        #expect(state.chapterBeingTitled == pages[2].persistentModelID)
        #expect(state.revealsChapterBeingTitled == false)

        state.endTitlingChapter()
        #expect(state.chapterBeingTitled == nil)
        // The next request scrolls to its chapter again.
        state.beginTitlingChapter(at: pages[2])
        #expect(state.revealsChapterBeingTitled)
    }

    /// The one write of a title: trimmed, by hand, and never an empty one — an emptied field keeps the name the chapter had.
    @Test func aTitleIsWrittenTrimmedAndNeverEmpty() {
        let (state, document, pages) = makeState()
        pages[3].sectionTitle = "Chapter 1"
        pages[3].sectionTitleIsAutomatic = true
        document.lastModified = .distantPast

        state.setChapterTitle("   ", for: pages[3])
        #expect(pages[3].sectionTitle == "Chapter 1")
        #expect(document.lastModified == .distantPast)

        state.setChapterTitle("  The Open Road \n", for: pages[3])
        #expect(pages[3].sectionTitle == "The Open Road")
        #expect(pages[3].sectionTitleIsAutomatic == false)
        #expect(document.lastModified != .distantPast)
    }

    // MARK: Review badge

    /// The badge counts every page of the chapter — not what a filter leaves of it — and pages before the first chapter belong to none.
    @Test func reviewProgressCountsEachChaptersPages() {
        let (_, _, pages) = makeState()
        pages[2].sectionTitle = "One"
        pages[5].sectionTitle = "Two"
        pages[0].isDone = true
        pages[2].isDone = true
        for page in pages[5...] { page.isDone = true }

        let progress = ChapterSections.reviewProgress(for: pages)
        #expect(progress.count == 2)
        #expect(progress[pages[2].persistentModelID] == ChapterReviewProgress(pageCount: 3, unreviewedCount: 2))
        #expect(progress[pages[5].persistentModelID] == ChapterReviewProgress(pageCount: 3, unreviewedCount: 0))
        #expect(progress[pages[5].persistentModelID]?.isFullyReviewed == true)
        #expect(progress[pages[0].persistentModelID] == nil)
    }

    // MARK: What the model is shown

    private func header(_ text: String, on pages: [Int], openingOn opening: Int? = nil) -> RunningText {
        RunningText(text: text, title: text, pages: pages, openingPages: opening.map { [$0] } ?? [], isAtTop: true, isCertain: true)
    }

    /// A line that starts repeating where the chapter starts is the chapter's running header; one that is also found before it, after its end, or over most of the document is the document's.
    @Test func repeatedLinesAreSortedIntoTheChaptersAndTheDocuments() {
        let detections = [
            header("The Great Book", on: Array(stride(from: 2, through: 58, by: 2))),
            header("The Wild Wood", on: [21, 23, 25, 27]),
            header("The Open Road", on: [11, 13, 15, 17]),
            header("Mr. Badger", on: [31, 33, 35]),
            header("42", on: [21, 22])
        ]
        // Chapter 3 runs from page 20 to page 29.
        let known = ChapterTitleSuggester.runningHeaders(in: detections, chapterPages: 20...29, endsAtNextChapter: true, documentPageCount: 60)
        #expect(known.chapter == ["The Wild Wood"])
        #expect(known.document == ["The Great Book"])

        // The last chapter marked so far: everything after page 20 counts as its pages. The header that begins with it comes first; the one that begins eleven pages in isn't taken for its own.
        let open = ChapterTitleSuggester.runningHeaders(in: detections, chapterPages: 20...60, endsAtNextChapter: false, documentPageCount: 60)
        #expect(open.chapter == ["The Wild Wood"])
        #expect(open.document == ["The Great Book"])

        // Nor is a line that starts repeating a few pages after the chapter's own header did: that is the next chapter's (here from page 24, the chapter's own from page 21 and — left and right pages — 22).
        let following = detections + [header("Chapter III", on: [22, 24, 26]), header("Dulce Domum", on: [24, 25, 26])]
        let first = ChapterTitleSuggester.runningHeaders(in: following, chapterPages: 20...60, endsAtNextChapter: false, documentPageCount: 60)
        #expect(first.chapter == ["The Wild Wood", "Chapter III"])

        // A chapter marked a page late: its predecessor's header is not its name.
        let late = ChapterTitleSuggester.runningHeaders(in: detections, chapterPages: 16...19, endsAtNextChapter: true, documentPageCount: 60)
        #expect(late.chapter.isEmpty)
        #expect(late.document == ["The Great Book", "The Open Road"])

        // A header whose own title stands on the chapter's first page is its name, however late it starts to run.
        let titled = detections + [header("The Piper", on: [31, 33], openingOn: 20)]
        #expect(ChapterTitleSuggester.runningHeaders(in: titled, chapterPages: 20...60, endsAtNextChapter: false, documentPageCount: 60).chapter.first == "The Piper")

        // "Chapter 3" on the left pages is no name, neither for the chapter nor for the document.
        var numbered = header("Chapter …", on: Array(stride(from: 2, through: 58, by: 2)))
        numbered.title = "Chapter"
        let withoutNumbers = ChapterTitleSuggester.runningHeaders(in: detections + [numbered], chapterPages: 20...29, endsAtNextChapter: true, documentPageCount: 60)
        #expect(withoutNumbers.chapter == ["The Wild Wood"])
        #expect(withoutNumbers.document == ["The Great Book"])
    }

    /// A page's text as the model gets it: its lines without the blank ones and the bare page numbers, cut at a line's end.
    @Test func aPageExcerptKeepsWholeLines() {
        let text = "  III  \n\nTHE WILD WOOD\n42\nThe Mole had long wanted to make the acquaintance of the Badger.\nHe seemed, by all accounts, to be such an important personage."
        #expect(ChapterTitleSuggester.excerpt(of: text, limit: 400) == "III\nTHE WILD WOOD\nThe Mole had long wanted to make the acquaintance of the Badger.\nHe seemed, by all accounts, to be such an important personage.")
        #expect(ChapterTitleSuggester.excerpt(of: text, limit: 30) == "III\nTHE WILD WOOD")
        #expect(ChapterTitleSuggester.excerpt(of: String(repeating: "x", count: 90), limit: 40).count == 40)
        #expect(ChapterTitleSuggester.excerpt(of: "\n \n7\n", limit: 40).isEmpty)
    }

    /// The whole gathering on a real project: the opening page and the page after it, the running headers Smart Cleanup's analysis finds, and the names that must not be offered.
    @Test func theDossierHasTheOpeningPagesAndTheRunningHeaders() async throws {
        // Body lines with nothing in common: lines that resemble each other across pages would be running headers too.
        let bodies = [
            "Spring cleaning began at dawn.", "A boat lay moored under the willows.", "Luncheon was spread on the grass.", "Otters know every backwater.",
            "", "Snow hid the path before dusk.", "Whiskers twitched behind each trunk.", "Somewhere a door-scraper waited.", "Firelight showed through the keyhole.",
            "Supper for two became supper for four.", "Tunnels ran under the whole wood.", "Hedgehogs ate porridge at the table.", "Morning brought the long walk home.", "Carols were sung outside the door."
        ]
        var texts: [String] = []
        for number in 1...14 {
            switch number {
            case 5:
                texts.append("III\nTHE WILD WOOD\nThe Mole had long wanted to make the acquaintance of the Badger.\n5")
            case 6...9:
                texts.append("The Great Book\nThe Wild Wood\n\(bodies[number - 1])\n\(number)")
            default:
                texts.append("The Great Book\n\(bodies[number - 1])\n\(number)")
            }
        }
        let (state, _, pages) = makeState(texts: texts)
        pages[1].sectionTitle = "The River Bank"
        pages[10].sectionTitle = "Mr. Badger"
        state.beginTitlingChapter(at: pages[4])
        #expect(pages[4].sectionTitle == ChapterSections.defaultTitle(forChapterNumber: 2))

        let evidence = try #require(ChapterTitleSuggester.evidence(forChapterStartingAt: pages[4]))
        #expect(evidence.chapterPages == 5...10)
        #expect(evidence.endsAtNextChapter)
        #expect(evidence.excludedNames.contains("The Great Book"))
        #expect(evidence.excludedNames.contains(ChapterSections.defaultTitle(forChapterNumber: 2)))
        #expect(evidence.excludedNames.contains("Mr. Badger"))

        let dossier = await ChapterTitleSuggester.completedDossier(from: evidence)
        #expect(dossier.chapterNumber == 2)
        #expect(dossier.documentPageCount == 14)
        #expect(dossier.openingPageText.hasPrefix("III\nTHE WILD WOOD\nThe Mole"))
        #expect(!dossier.openingPageText.hasSuffix("5"))
        #expect(dossier.followingPageText.hasPrefix("The Great Book\nThe Wild Wood"))
        #expect(dossier.chapterHeaders.map { $0.lowercased() } == ["the wild wood"])
        #expect(dossier.documentHeaders == ["The Great Book"])
        #expect(dossier.otherChapterTitles == ["The River Bank", "Mr. Badger"])

        let prompt = ChapterTitleSuggester.prompt(for: dossier)
        #expect(prompt.contains("THE WILD WOOD"))
        #expect(prompt.contains("Snow hid the path before dusk."))
        #expect(prompt.hasSuffix(ChapterTitleSuggester.closingInstruction))
    }

    /// A page that hasn't been read yet has nothing to show the model, and a page that opens the next chapter says nothing about this one.
    @Test func thereIsNoEvidenceWithoutTextAndTheNextChapterIsLeftOut() throws {
        let (_, _, pages) = makeState(texts: ["Opening of one", "Opening of two", "More of two"])
        pages[0].sectionTitle = "One"
        pages[1].sectionTitle = "Two"

        let evidence = try #require(ChapterTitleSuggester.evidence(forChapterStartingAt: pages[0]))
        #expect(evidence.dossier.openingPageText == "Opening of one")
        #expect(evidence.dossier.followingPageText.isEmpty)
        #expect(evidence.chapterPages == 1...1)

        pages[1].recognitionState = .pending
        #expect(ChapterTitleSuggester.evidence(forChapterStartingAt: pages[1]) == nil)
    }

    /// However much text the pages hold, the prompt keeps its size and its closing instruction.
    @Test func theChapterPromptKeepsItsInstruction() {
        var dossier = ChapterTitleSuggester.Dossier()
        dossier.documentPageCount = 300
        dossier.openingPageText = String(repeating: "A long line of body text from the opening page.\n", count: 200)
        dossier.followingPageText = String(repeating: "A long line of body text from the next page.\n", count: 200)
        dossier.chapterHeaders = ["The Wild Wood"]
        let prompt = ChapterTitleSuggester.prompt(for: dossier)
        #expect(prompt.count <= 3200)
        #expect(prompt.hasSuffix(ChapterTitleSuggester.closingInstruction))
        // What decides the name comes before what merely fills the limit.
        #expect(prompt.contains("The Wild Wood"))

        let request = ProjectTitleSuggester.Request.standard(for: .chapterSuggestions)
        #expect(request.instructions == ChapterTitleSuggester.sessionInstructions)
        #expect(request.closingInstruction == ChapterTitleSuggester.closingInstruction)
        #expect(request.options == .guidedStandard)
    }

    /// "Suggest chapter titles" (Settings ▸ Editor) is its own setting, on until someone turns it off — and nothing to do with the titling of projects.
    @Test func chapterSuggestionsHaveTheirOwnSetting() {
        let defaults = Fixtures.defaults("chapterSuggestionsSetting")
        #expect(ChapterTitleSuggester.isEnabled(in: defaults))
        defaults.set(false, forKey: DefaultsKey.autoTitleProjects)
        #expect(ChapterTitleSuggester.isEnabled(in: defaults))
        #expect(!ProjectTitleSuggester.isEnabled(in: defaults))

        defaults.set(false, forKey: DefaultsKey.suggestChapterTitles)
        defaults.set(true, forKey: DefaultsKey.autoTitleProjects)
        #expect(!ChapterTitleSuggester.isEnabled(in: defaults))
        #expect(ProjectTitleSuggester.isEnabled(in: defaults))
    }

    /// A chapter is never offered the name it has, its project's name, or another chapter's.
    @Test func severalNamesCanBeKeptOutOfTheSuggestions() {
        let answer = ["The Great Book", "Chapter 2", "The Wild Wood", "the river bank", "A Walk in Winter"]
        let offered = ProjectTitleSuggester.suggestions(in: answer, isComplete: true, excluding: ["Chapter 2", "The Great Book", "The River Bank"])
        #expect(offered == ["The Wild Wood", "A Walk in Winter"])
    }

    // MARK: Where the names go

    /// In the page list the names go above the field, growing upward, and under it only when a full column wouldn't fit above.
    @Test func chapterSuggestionsGoAboveTheField() {
        let container = CGSize(width: 220, height: 600)
        let size = CGSize(width: 160, height: 32)
        let gap = RenameSuggestionPlacement.gap

        let field = CGRect(x: 30, y: 300, width: 150, height: 16)
        let above = RenameSuggestionPlacement.origin(for: size, reserving: 104, beside: field, in: container, prefersAbove: true)
        #expect(above.y == field.minY - gap - size.height)

        // At the top of the list there is no room for three names above: all of them go underneath, from the first.
        let top = CGRect(x: 30, y: 40, width: 150, height: 16)
        let under = RenameSuggestionPlacement.origin(for: size, reserving: 104, beside: top, in: container, prefersAbove: true)
        #expect(under.y == top.maxY + gap)

        // Without the preference, as beside a project's name: underneath.
        #expect(RenameSuggestionPlacement.origin(for: size, reserving: 104, beside: field, in: container).y == field.maxY + gap)
    }
}
